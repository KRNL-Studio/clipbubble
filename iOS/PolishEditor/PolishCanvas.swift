import QuartzCore
import SwiftUI
import UIKit

struct PolishCanvas: UIViewRepresentable {
    @ObservedObject var session: PolishSession
    let acceptsInput: Bool
    var showsStylePreview = false
    /// Room the Style sheet takes at the bottom. The canvas recenters inside the rest with its own spring, so the
    /// view never changes size mid-animation (which stretched its drawing for a frame or two).
    var bottomInset: CGFloat = 0
    let copy: () -> Void
    let save: () -> Void
    let close: () -> Void
    var privacyAction: ((PolishPrivacyAction) -> Void)?

    func makeUIView(context: Context) -> PolishCanvasView { PolishCanvasView(session: session) }
    func updateUIView(_ view: PolishCanvasView, context: Context) {
        view.onCopy = copy
        view.onSave = save
        view.onClose = close
        view.onPrivacyAction = privacyAction
        view.acceptsInput = acceptsInput
        view.showsStylePreview = showsStylePreview
        view.bottomInset = bottomInset
        view.update()
    }
}

/// Weak proxy so `CADisplayLink` never creates a retain cycle with `PolishCanvasView`.
private final class DisplayLinkDriver {
    private var link: CADisplayLink?
    private let tick: (CFTimeInterval) -> Void

    init(tick: @escaping (CFTimeInterval) -> Void) {
        self.tick = tick
    }

    var isRunning: Bool { link != nil }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        let dt = min(max(link.targetTimestamp - link.timestamp, 1.0 / 240.0), 1.0 / 30.0)
        tick(dt)
    }

    deinit {
        link?.invalidate()
    }
}

@MainActor
final class PolishCanvasView: UIView, UIGestureRecognizerDelegate {
    private struct Geometry {
        let doc: PolishDoc
        let layout: PolishLayout
        let scale: CGFloat
        let origin: CGPoint

        func view(_ p: CGPoint) -> CGPoint {
            let pixel = layout.toCanvas(p, crop: doc.crop)
            return CGPoint(x: origin.x + pixel.x * scale, y: origin.y + pixel.y * scale)
        }

        func source(_ p: CGPoint) -> CGPoint {
            layout.toSource(CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale), crop: doc.crop)
        }

        func view(_ r: CGRect) -> CGRect { MarkPainter.rectOnCanvas(r, view) }
        var pixelsPerPoint: CGFloat { 1 / max(0.0001, scale * layout.scale) }
    }

    private struct LayoutKey: Equatable {
        let crop: CGRect
        let style: PolishStyle
    }

    private struct AccessibilityKey: Equatable {
        let zoomPercent: Int
        let tool: PolishTool
        let selectedID: UUID?
        let selectedKind: Mark.Kind?
    }

    private enum CropEdge: Equatable {
        case top, bottom, left, right
    }

    private enum Handle: Equatable {
        case corner(CGPoint)
        case edge(CropEdge)
        case point(Int)
        case rotate
        case size
    }

    private enum Drag {
        case new(Mark)
        case move(Mark)
        case handle(Mark, Handle)
        case crop(CGRect, Handle?)
        case newCrop
        case pick
    }

    private struct CameraSpring {
        var targetZoom: CGFloat
        var targetOffset: CGPoint
        var vZoom: CGFloat = 0
        var vOffset: CGPoint = .zero
        var omega: CGFloat = 19
    }

    private static let brandAccent = UIColor(Brand.tint)

    private nonisolated static let handleHitRadius: CGFloat = 26
    private nonisolated static let doubleTapZoomScale: CGFloat = 2.2
    private nonisolated static let maxZoom: CGFloat = 8
    private nonisolated static let minZoom: CGFloat = 0.5
    private nonisolated static let maxLiveBaseSide: CGFloat = 1800

    private let session: PolishSession
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    var onPrivacyAction: ((PolishPrivacyAction) -> Void)?
    var acceptsInput = true {
        didSet {
            guard acceptsInput != oldValue else { return }
            if !acceptsInput {
                stopDrag(cancelled: true)
            }
            syncFirstResponder()
        }
    }

    private func syncFirstResponder() {
        // Never mutate the responder chain synchronously inside SwiftUI's updateUIView pass:
        // resigning while a sheet presentation is starting can stall the main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.acceptsInput, self.window != nil {
                if !self.isFirstResponder { self.becomeFirstResponder() }
            } else if self.isFirstResponder {
                self.resignFirstResponder()
            }
        }
    }

    // Camera state
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var cameraSpring: CameraSpring?
    private var displayLink: DisplayLinkDriver?
    private var isPinching = false
    private var isPanning = false
    private var isCameraGestureActive: Bool { isPinching || isPanning }

    // Stage inset (the Style sheet's footprint), eased on the display link.
    private var currentBottomInset: CGFloat = 0
    private var bottomInsetVelocity: CGFloat = 0
    private var animatingInset = false
    var bottomInset: CGFloat = 0 {
        didSet {
            guard abs(bottomInset - oldValue) > 0.5 else { return }
            // On dismissal the toolbars take their space back in the same layout pass.
            // Animating the former sheet inset on that shorter canvas would shrink the image twice.
            if bottomInset <= 0 || UIAccessibility.isReduceMotionEnabled || window == nil || bounds.height <= 1 {
                animatingInset = false
                bottomInsetVelocity = 0
                currentBottomInset = bottomInset
                setNeedsDisplay()
            } else {
                animatingInset = true
                startDisplayLinkIfNeeded()
            }
        }
    }

    /// Where the canvas is laid out: the view minus whatever the Style sheet covers, never collapsing completely.
    var stage: CGRect {
        guard showsStylePreview else { return bounds }
        let inset = min(max(0, currentBottomInset), max(0, bounds.height - 120))
        return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height - inset)
    }

    // Gesture & drag state
    private var singleFingerDoubleTap: UITapGestureRecognizer?
    private var lastTool: PolishTool?
    private var drag: Drag?
    private var activeHandle: Handle?
    private var hasMoved = false
    private var touch: UITouch?
    private var start = CGPoint.zero
    private var before: PolishDoc?
    private var selectionBeforeDrag: UUID?
    private var pendingDeselect = false
    private var tappedAlreadySelected = false
    private var draft: Mark?
    private var magnifyAt: CGPoint?
    private var rotatingBadge: (angle: CGFloat, snapped: Bool, point: CGPoint)?
    private var lastSnappedRotation: CGFloat?
    private var wasShapeSnapped = false
    private var wasCropEdgeSnapped = false

    // Tap-to-redact state
    private var pickTimer: Task<Void, Never>?
    private var pickWord = false
    private var pickHit: RedactPick.Hit?
    private var pickBand: CGRect?
    private var pickedRects: [CGRect] = []

    // Async rendering & caches
    private var cachedLayout: (key: LayoutKey, layout: PolishLayout)?
    private var cachedAccessibility: AccessibilityKey?
    private var baseDoc: PolishDoc?
    private var baseLayout: PolishLayout?
    private var baseImage: CGImage?
    private var previousBaseImage: CGImage?
    private var baseFadeProgress: CGFloat = 1
    private var baseRender: Task<Void, Never>?
    private var stylePreview: (doc: PolishDoc, image: CGImage)?
    private var bridgedPreview: (doc: PolishDoc, image: CGImage)?
    private var styleRender: Task<Void, Never>?

    // Tactile haptics
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let selectionFeedback = UISelectionFeedbackGenerator()

    var showsStylePreview = false {
        didSet {
            guard showsStylePreview != oldValue else { return }
            if showsStylePreview {
                stopDrag(cancelled: true)
                stopCameraAnimation()
                bridgedPreview = nil
                // The preview is always shown fitted; return to the same framing so closing the sheet doesn't jump.
                zoom = 1
                offset = .zero
            } else {
                styleRender?.cancel()
                styleRender = nil
                // Keep the already-rendered preview as a zero-hitch bridge until the full-res base finishes.
                bridgedPreview = stylePreview
                stylePreview = nil
                requestBaseRender()
            }
        }
    }

    init(session: PolishSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .clear
        contentMode = .redraw
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityLabel = "Screenshot canvas"
        accessibilityHint = "Pinch to zoom, drag with two fingers to pan, double-tap to zoom in or out, or double-tap with two fingers to fit."
        session.cancelInteraction = { [weak self] in self?.stopDrag(cancelled: true) }

        displayLink = DisplayLinkDriver { [weak self] dt in
            MainActor.assumeIsolated { self?.stepAnimations(dt: dt) }
        }

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        addGestureRecognizer(pan)

        let twoFingerFit = UITapGestureRecognizer(target: self, action: #selector(twoFingerFitTapped))
        twoFingerFit.numberOfTapsRequired = 2
        twoFingerFit.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerFit)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        doubleTap.delegate = self
        // Taps (deselect, cycling overlapping marks) land at once instead of waiting out the double-tap window.
        doubleTap.delaysTouchesEnded = false
        addGestureRecognizer(doubleTap)
        singleFingerDoubleTap = doubleTap

        _ = registerForTraitChanges([UITraitUserInterfaceStyle.self], action: #selector(appearanceDidChange))
    }

    @objc private func appearanceDidChange() {
        setNeedsDisplay()
    }

    required init?(coder: NSCoder) { nil }
    override var canBecomeFirstResponder: Bool { acceptsInput }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if acceptsInput { syncFirstResponder() }
            if showsStylePreview {
                requestStylePreview()
            } else {
                requestBaseRender()
            }
        } else {
            stopDrag(cancelled: true)
            stopCameraAnimation()
            displayLink?.stop()
            baseRender?.cancel()
            baseRender = nil
            styleRender?.cancel()
            styleRender = nil
            previousBaseImage = nil
            baseFadeProgress = 1
            animatingInset = false
            currentBottomInset = bottomInset
            bottomInsetVelocity = 0
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        if !isCameraGestureActive, cameraSpring == nil {
            let clamped = clampedOffset(offset, zoom: zoom, layout: layout(for: activeDoc))
            if hypot(clamped.x - offset.x, clamped.y - offset.y) > 0.5 {
                offset = clamped
                setNeedsDisplay()
            }
        }
    }

    func update() {
        if let lastTool, (lastTool == .crop) != (session.tool == .crop) {
            resetCamera(animated: true, haptic: false)
        }
        lastTool = session.tool
        if showsStylePreview {
            requestStylePreview()
        } else {
            requestBaseRender()
        }
        refreshAccessibility()
        setNeedsDisplay()
    }

    // MARK: - Geometry & Layout Cache

    private var activeDoc: PolishDoc {
        var doc = session.doc
        if session.tool == .crop {
            doc.crop = session.sourceBounds
            doc.style = PolishPreset.builtIn[0].style
        }
        return doc
    }

    private func layout(for doc: PolishDoc) -> PolishLayout {
        let key = LayoutKey(crop: doc.crop, style: doc.style)
        if let cached = cachedLayout, cached.key == key { return cached.layout }
        let computed = PolishLayout(doc: doc)
        cachedLayout = (key, computed)
        return computed
    }

    private func fitScale(for layout: PolishLayout) -> CGFloat {
        let available = stage.insetBy(dx: 14, dy: 18)
        guard available.width > 1, available.height > 1,
              layout.canvas.width > 0, layout.canvas.height > 0 else { return 0.001 }
        return max(0.001, min(available.width / layout.canvas.width, available.height / layout.canvas.height))
    }

    private var geometry: Geometry {
        let doc = activeDoc
        let layout = layout(for: doc)
        let scale = fitScale(for: layout) * zoom
        return Geometry(doc: doc, layout: layout, scale: scale,
                        origin: CGPoint(x: stage.midX - layout.canvas.width * scale / 2 + offset.x,
                                        y: stage.midY - layout.canvas.height * scale / 2 + offset.y))
    }

    private var resolvedAccent: UIColor {
        Self.brandAccent.resolvedColor(with: traitCollection)
    }

    private var accentForeground: UIColor {
        UIColor(Brand.onSelected).resolvedColor(with: traitCollection)
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard bounds.width > 1, bounds.height > 1, let context = UIGraphicsGetCurrentContext() else { return }
        context.interpolationQuality = .high
        let g = geometry

        if showsStylePreview {
            if let stylePreview,
               stylePreview.doc.crop == session.doc.crop,
               stylePreview.doc.marks == session.doc.marks {
                let width = CGFloat(stylePreview.image.width), height = CGFloat(stylePreview.image.height)
                let available = stage.insetBy(dx: 14, dy: 18)
                if available.width > 1, available.height > 1, width > 0, height > 0 {
                    let scale = min(available.width / width, available.height / height)
                    let imageRect = CGRect(x: available.midX - width * scale / 2,
                                           y: available.midY - height * scale / 2,
                                           width: width * scale,
                                           height: height * scale)
                    PolishRenderer.drawImage(stylePreview.image, in: imageRect, ctx: context)
                }
            } else {
                drawCanvas(g, in: context)
            }
            return
        }

        drawCanvas(g, in: context)

        if session.tool == .crop {
            drawCrop(g, in: context)
        } else if let mark = session.selected, session.tool == .select {
            drawSelection(mark, g, in: context)
        }
        if session.tool == .pick {
            drawTapTargets(g, in: context)
        }
        if let badge = rotatingBadge {
            drawPillBadge(text: "\(Int(badge.angle.rounded()))°",
                          near: badge.point,
                          accented: badge.snapped,
                          in: context)
        }
        if session.tool == .crop, hasMoved, drag != nil {
            drawCropDimensionBadge(g, in: context)
        }
        if let point = magnifyAt {
            drawLoupe(at: point, g, in: context)
        }
    }

    // MARK: - Asynchronous Rendering Pipeline

    /// Render at most one style preview at a time, then catch up to the latest slider value.
    private func requestStylePreview() {
        guard showsStylePreview, styleRender == nil, stylePreview?.doc != session.doc else { return }
        let doc = session.doc
        let source = session.input.preview
        let units = session.input.originalUnits, colors = session.pictureColors
        let size = layout(for: doc).canvas
        let maxDim = max(size.width, size.height)
        let scale = maxDim > 0 ? min(1, 960 / maxDim) : 1
        styleRender = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                autoreleasepool { PolishRenderer.render(doc, source: source, scale: scale, originalUnits: units, picture: colors) }
            }.value
            guard let self, !Task.isCancelled else { return }
            if let image { stylePreview = (doc, image) }
            styleRender = nil
            setNeedsDisplay()
            requestStylePreview()
        }
    }

    /// Render the static canvas base (background, card shadow, frame, blurred backdrop) off the main thread.
    private func requestBaseRender() {
        guard !showsStylePreview, session.tool != .crop, baseRender == nil else { return }
        let doc = session.doc
        let base = backgroundDocument(for: doc)
        guard baseDoc != base else {
            if bridgedPreview != nil { bridgedPreview = nil }
            return
        }
        // Keep 120fps locked while actively dragging a redaction over a blurred background;
        // the blur refreshes immediately on touch-up.
        if drag != nil, doc.style.background == .blurred, isEditingRedaction { return }

        let source = session.input.preview
        let units = session.input.originalUnits, colors = session.pictureColors
        let computedLayout = layout(for: base)
        let maxDim = max(computedLayout.canvas.width, computedLayout.canvas.height)
        let scale = maxDim > Self.maxLiveBaseSide ? Self.maxLiveBaseSide / maxDim : 1

        baseRender = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                autoreleasepool {
                    PolishRenderer.render(base, source: source, scale: scale, marks: false, originalUnits: units, picture: colors)
                }
            }.value
            guard let self, !Task.isCancelled else { return }
            baseRender = nil
            if let image {
                let sameGeometry = baseDoc?.crop == base.crop && baseLayout == computedLayout
                let canCrossfade = sameGeometry && bridgedPreview == nil && baseImage != nil
                    && !UIAccessibility.isReduceMotionEnabled
                if canCrossfade {
                    previousBaseImage = baseImage
                    baseFadeProgress = 0
                    startDisplayLinkIfNeeded()
                } else {
                    previousBaseImage = nil
                    baseFadeProgress = 1
                }
                baseDoc = base
                baseLayout = computedLayout
                baseImage = image
                bridgedPreview = nil
                setNeedsDisplay()
            }
            requestBaseRender()
        }
    }

    private var isEditingRedaction: Bool {
        switch drag {
        case .new(let mark) where mark.kind == .redact: return true
        case .move(let mark) where mark.kind == .redact: return true
        case .handle(let mark, _) where mark.kind == .redact: return true
        default: return false
        }
    }

    private func backgroundDocument(for doc: PolishDoc) -> PolishDoc {
        var base = doc
        base.marks = doc.style.background == .blurred ? doc.marks.filter { $0.kind == .redact } : []
        return base
    }

    private func drawCanvas(_ g: Geometry, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.interpolationQuality = .high
        context.translateBy(x: g.origin.x, y: g.origin.y)
        context.scaleBy(x: g.scale, y: g.scale)
        let canvas = CGRect(origin: .zero, size: g.layout.canvas)

        if session.tool == .crop {
            PolishRenderer.drawImage(session.input.preview, in: canvas, ctx: context)
            MarkPainter.draw(session.doc.marks, doc: g.doc, source: session.input.preview, layout: g.layout,
                             in: context, originalUnits: session.input.originalUnits)
            return
        }

        // Seamless zero-hitch bridge immediately after dismissing the Style sheet.
        if let bridged = bridgedPreview {
            if bridged.doc == g.doc && bridged.doc.marks == session.doc.marks && draft == nil {
                PolishRenderer.drawImage(bridged.image, in: canvas, ctx: context)
                return
            } else {
                bridgedPreview = nil
            }
        }

        let base = backgroundDocument(for: g.doc)
        if baseDoc == base, let baseImage {
            if let prev = previousBaseImage, baseFadeProgress < 1 {
                PolishRenderer.drawImage(prev, in: canvas, ctx: context)
                context.saveGState()
                context.setAlpha(baseFadeProgress)
                PolishRenderer.drawImage(baseImage, in: canvas, ctx: context)
                context.restoreGState()
            } else {
                PolishRenderer.drawImage(baseImage, in: canvas, ctx: context)
            }
        } else if let baseImage, let baseDoc, baseDoc.crop == base.crop, baseLayout == g.layout {
            // Same card geometry while new background/blur renders asynchronously.
            PolishRenderer.drawImage(baseImage, in: canvas, ctx: context)
            requestBaseRender()
        } else {
            // Instant lightweight fallback on frame 0 or after crop/layout change so nothing blocks or misaligns.
            drawFastFallbackBase(g, in: context)
            requestBaseRender()
        }

        context.addPath(g.layout.outline())
        context.clip()
        var marks = session.doc.marks
        if let draft { marks.append(draft) }
        MarkPainter.draw(marks, doc: g.doc, source: session.input.preview, layout: g.layout, in: context,
                         originalUnits: session.input.originalUnits)
    }

    /// Lightweight synchronous base drawn only during the ~10ms window before an async render finishes.
    private func drawFastFallbackBase(_ g: Geometry, in context: CGContext) {
        let canvas = CGRect(origin: .zero, size: g.layout.canvas)
        let style = g.doc.style
        if !PolishRenderer.paintBackground(style, picture: session.pictureColors, in: canvas, ctx: context, quick: true) {
            context.setFillColor(UIColor.secondarySystemFill.resolvedColor(with: traitCollection).cgColor)
            context.fill(canvas)
        }
        PolishRenderer.drawRim(style, in: context, L: g.layout)

        let source = session.input.preview
        let sourceBounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let bounds = g.doc.crop.integral.intersection(sourceBounds)
        let cropped = bounds == sourceBounds ? source : (bounds.isEmpty ? nil : source.cropping(to: bounds))
        let cardPath = g.layout.outline()

        context.saveGState()
        context.addPath(cardPath)
        context.clip()
        if g.layout.titleBar > 0 {
            let bar = CGRect(x: g.layout.card.minX, y: g.layout.card.minY,
                             width: g.layout.card.width, height: g.layout.titleBar)
            context.setFillColor(style.frame == .dark
                                 ? CGColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)
                                 : CGColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1))
            context.fill(bar)
        }
        if let cropped {
            if style.inset > 0 { PolishRenderer.fillInset(PolishRenderer.edgeColor(of: cropped), in: context, L: g.layout) }
            PolishRenderer.drawImage(cropped, in: g.layout.image, ctx: context)
        }
        context.restoreGState()

        if g.layout.titleBar > 0 || g.layout.radius > 0, !style.isPlain {
            context.addPath(PolishRenderer.hairline(g.layout))
            context.setStrokeColor(gray: 0, alpha: style.frame == .dark ? 0.5 : 0.12)
            context.setLineWidth(max(1, g.layout.scale))
            context.strokePath()
        }
    }

    // MARK: - Overlays

    private func drawCrop(_ g: Geometry, in context: CGContext) {
        let r = g.view(session.doc.crop)
        let frame = g.view(session.sourceBounds)
        let draggingCrop: Bool
        switch drag {
        case .crop, .newCrop: draggingCrop = hasMoved
        default: draggingCrop = false
        }

        context.saveGState()
        defer { context.restoreGState() }

        // Darkened outer scrim
        context.addRect(frame)
        context.addRect(r)
        context.setFillColor(UIColor.black.withAlphaComponent(draggingCrop ? 0.66 : 0.56).cgColor)
        context.fillPath(using: .evenOdd)

        // Rule-of-thirds grid (subtle at rest, crisp while adjusting)
        let gridAlpha: CGFloat = draggingCrop ? 0.62 : 0.24
        context.setStrokeColor(UIColor.white.withAlphaComponent(gridAlpha).cgColor)
        context.setLineWidth(0.75)
        for third in [1.0 / 3, 2.0 / 3] {
            let x = r.minX + r.width * third
            let y = r.minY + r.height * third
            context.move(to: CGPoint(x: x, y: r.minY))
            context.addLine(to: CGPoint(x: x, y: r.maxY))
            context.move(to: CGPoint(x: r.minX, y: y))
            context.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        context.strokePath()

        // Crisp hairline border
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(1)
        context.stroke(r)

        // Pro-grade L-shaped corner brackets + edge midpoint bars with subtle drop shadow
        let cornerArm = min(22, max(8, min(r.width, r.height) * 0.3))
        let thick: CGFloat = 3.5
        let inset = thick * 0.25

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 1), blur: 3,
                          color: UIColor.black.withAlphaComponent(0.45).cgColor)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(thick)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // Top-left
        context.move(to: CGPoint(x: r.minX - inset, y: r.minY + cornerArm))
        context.addLine(to: CGPoint(x: r.minX - inset, y: r.minY - inset))
        context.addLine(to: CGPoint(x: r.minX + cornerArm, y: r.minY - inset))
        // Top-right
        context.move(to: CGPoint(x: r.maxX - cornerArm, y: r.minY - inset))
        context.addLine(to: CGPoint(x: r.maxX + inset, y: r.minY - inset))
        context.addLine(to: CGPoint(x: r.maxX + inset, y: r.minY + cornerArm))
        // Bottom-right
        context.move(to: CGPoint(x: r.maxX + inset, y: r.maxY - cornerArm))
        context.addLine(to: CGPoint(x: r.maxX + inset, y: r.maxY + inset))
        context.addLine(to: CGPoint(x: r.maxX - cornerArm, y: r.maxY + inset))
        // Bottom-left
        context.move(to: CGPoint(x: r.minX + cornerArm, y: r.maxY + inset))
        context.addLine(to: CGPoint(x: r.minX - inset, y: r.maxY + inset))
        context.addLine(to: CGPoint(x: r.minX - inset, y: r.maxY - cornerArm))
        context.strokePath()

        // Draggable edge midpoint bars
        let hBar = min(28, r.width * 0.26)
        if r.width >= 56 {
            for (edge, y) in [(CropEdge.top, r.minY - inset), (CropEdge.bottom, r.maxY + inset)] {
                let isActive = activeHandle == .edge(edge)
                context.setStrokeColor((isActive ? resolvedAccent : UIColor.white).cgColor)
                context.setLineWidth(isActive ? 4.5 : thick)
                context.move(to: CGPoint(x: r.midX - hBar / 2, y: y))
                context.addLine(to: CGPoint(x: r.midX + hBar / 2, y: y))
                context.strokePath()
            }
        }
        let vBar = min(28, r.height * 0.26)
        if r.height >= 56 {
            for (edge, x) in [(CropEdge.left, r.minX - inset), (CropEdge.right, r.maxX + inset)] {
                let isActive = activeHandle == .edge(edge)
                context.setStrokeColor((isActive ? resolvedAccent : UIColor.white).cgColor)
                context.setLineWidth(isActive ? 4.5 : thick)
                context.move(to: CGPoint(x: x, y: r.midY - vBar / 2))
                context.addLine(to: CGPoint(x: x, y: r.midY + vBar / 2))
                context.strokePath()
            }
        }
        context.restoreGState()
    }

    private func drawCropDimensionBadge(_ g: Geometry, in context: CGContext) {
        let crop = session.doc.crop
        let units = session.input.originalUnits
        let w = max(1, Int((crop.width * units.width).rounded()))
        let h = max(1, Int((crop.height * units.height).rounded()))
        let viewRect = g.view(crop)
        let anchor = CGPoint(x: viewRect.midX, y: viewRect.minY - 22)
        drawPillBadge(text: "\(w) × \(h)", near: anchor, accented: wasCropEdgeSnapped, in: context)
    }

    private func drawSelection(_ mark: Mark, _ g: Geometry, in context: CGContext) {
        let accent = resolvedAccent
        context.saveGState()
        defer { context.restoreGState() }

        if mark.isLiney {
            // Clean tangent guide for bent arrows instead of a cluttered bounding rectangle.
            if mark.kind == .arrow, mark.bend != nil {
                let a = g.view(mark.a), b = g.view(mark.b), c = g.view(mark.bendHandle)
                context.saveGState()
                context.setStrokeColor(UIColor.white.withAlphaComponent(0.55).cgColor)
                context.setLineWidth(2.5)
                context.setLineDash(phase: 0, lengths: [4, 4])
                context.move(to: a); context.addLine(to: c); context.addLine(to: b)
                context.strokePath()
                context.setStrokeColor(accent.withAlphaComponent(0.8).cgColor)
                context.setLineWidth(1.25)
                context.move(to: a); context.addLine(to: c); context.addLine(to: b)
                context.strokePath()
                context.restoreGState()
            }
        } else {
            let box = corners(of: mark.unrotatedBounds).map { g.view($0.applying(mark.rotationTransform)) }
            context.saveGState()
            context.setLineJoin(.round)
            context.setLineCap(.round)
            // Soft outer halo so selection reads crisply on both white and dark screenshots.
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.7).cgColor)
            context.setLineWidth(3)
            context.addLines(between: box)
            context.closePath()
            context.strokePath()

            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(1.5)
            context.addLines(between: box)
            context.closePath()
            context.strokePath()
            context.restoreGState()
        }

        for (handle, point) in handles(for: mark, g) {
            let isActive = activeHandle == handle
            if case .rotate = handle {
                let topCenter = g.view(CGPoint(x: mark.unrotatedBounds.midX, y: mark.unrotatedBounds.minY)
                    .applying(mark.rotationTransform))
                context.saveGState()
                context.setStrokeColor(UIColor.white.withAlphaComponent(0.75).cgColor)
                context.setLineWidth(3)
                context.move(to: topCenter)
                context.addLine(to: point)
                context.strokePath()
                context.setStrokeColor(accent.cgColor)
                context.setLineWidth(1.5)
                context.move(to: topCenter)
                context.addLine(to: point)
                context.strokePath()
                context.restoreGState()
                drawRotateHandle(point, accent: accent, active: isActive, in: context)
            } else if case .point(2) = handle {
                drawBendHandle(point, accent: accent, active: isActive, in: context)
            } else {
                drawHandle(point, color: accent, active: isActive, in: context)
            }
        }
    }

    private func drawHandle(_ point: CGPoint, color: UIColor, active: Bool = false, in context: CGContext) {
        let radius: CGFloat = active ? 8 : 6.5
        let r = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.saveGState()
        if active {
            context.setFillColor(color.withAlphaComponent(0.24).cgColor)
            context.fillEllipse(in: r.insetBy(dx: -5, dy: -5))
        }
        context.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 4,
                          color: UIColor.black.withAlphaComponent(0.28).cgColor)
        context.setFillColor(UIColor.white.cgColor)
        context.fillEllipse(in: r)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(active ? 2.5 : 2)
        context.strokeEllipse(in: r)
        context.restoreGState()
    }

    private func drawBendHandle(_ point: CGPoint, accent: UIColor, active: Bool, in context: CGContext) {
        let half: CGFloat = active ? 8.5 : 7
        let diamond = CGMutablePath()
        diamond.move(to: CGPoint(x: point.x, y: point.y - half))
        diamond.addLine(to: CGPoint(x: point.x + half, y: point.y))
        diamond.addLine(to: CGPoint(x: point.x, y: point.y + half))
        diamond.addLine(to: CGPoint(x: point.x - half, y: point.y))
        diamond.closeSubpath()

        context.saveGState()
        if active {
            context.setFillColor(accent.withAlphaComponent(0.24).cgColor)
            context.fillEllipse(in: CGRect(x: point.x - 13, y: point.y - 13, width: 26, height: 26))
        }
        context.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 4,
                          color: UIColor.black.withAlphaComponent(0.3).cgColor)
        context.setFillColor(accent.cgColor)
        context.addPath(diamond)
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(2)
        context.setLineJoin(.round)
        context.addPath(diamond)
        context.strokePath()
        context.restoreGState()
    }

    private func drawRotateHandle(_ point: CGPoint, accent: UIColor, active: Bool, in context: CGContext) {
        let radius: CGFloat = active ? 9.5 : 8
        let r = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.saveGState()
        if active {
            context.setFillColor(accent.withAlphaComponent(0.24).cgColor)
            context.fillEllipse(in: r.insetBy(dx: -5, dy: -5))
        }
        context.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 4,
                          color: UIColor.black.withAlphaComponent(0.28).cgColor)
        context.setFillColor((active ? accent : UIColor.white).cgColor)
        context.fillEllipse(in: r)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor((active ? UIColor.white : accent).cgColor)
        context.setLineWidth(2)
        context.strokeEllipse(in: r)

        // Subtle curved-arrow rotation glyph inside the knob.
        let glyphColor = active ? accentForeground : accent
        let arcRadius: CGFloat = 3.6
        context.setStrokeColor(glyphColor.cgColor)
        context.setLineWidth(1.4)
        context.setLineCap(.round)
        context.addArc(center: point, radius: arcRadius, startAngle: -.pi * 0.75, endAngle: .pi * 0.55, clockwise: false)
        context.strokePath()
        context.restoreGState()
    }

    private func drawPillBadge(text: String, near point: CGPoint, accented: Bool, in context: CGContext) {
        let font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let textColor: UIColor = accented ? accentForeground : .white
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        let size = (text as NSString).size(withAttributes: attrs)
        let padX: CGFloat = 9, padY: CGFloat = 4
        let pillW = size.width + padX * 2
        let pillH = size.height + padY * 2
        let safeTop = safeAreaInsets.top + 8
        let safeBottom = bounds.height - safeAreaInsets.bottom - 8
        let cx = min(max(pillW / 2 + 10, point.x), bounds.width - pillW / 2 - 10)
        let cy = min(max(safeTop + pillH / 2, point.y), safeBottom - pillH / 2)
        let pill = CGRect(x: cx - pillW / 2, y: cy - pillH / 2, width: pillW, height: pillH)
        let path = CGPath(roundedRect: pill, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 2), blur: 6,
                          color: UIColor.black.withAlphaComponent(0.28).cgColor)
        context.setFillColor((accented ? resolvedAccent : UIColor(white: 0.12, alpha: 0.86)).cgColor)
        context.addPath(path)
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor(UIColor.white.withAlphaComponent(accented ? 0.4 : 0.18).cgColor)
        context.setLineWidth(0.75)
        context.addPath(path)
        context.strokePath()

        (text as NSString).draw(at: CGPoint(x: pill.minX + padX, y: pill.minY + padY), withAttributes: attrs)
        context.restoreGState()
    }

    private func drawTapTargets(_ g: Geometry, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: g.view(session.doc.crop))
        let accent = resolvedAccent
        let outlines = CGMutablePath()
        let covers = session.doc.marks.filter { $0.kind == .redact }.map(\.rect)
        for target in session.tapTargets ?? [] {
            if !covers.contains(where: { $0.contains(target.rect) }) {
                let r = g.view(target.rect).insetBy(dx: -1.5, dy: -1.5)
                let cr = min(5, min(r.width, r.height) * 0.25)
                outlines.addRoundedRect(in: r, cornerWidth: cr, cornerHeight: cr)
            }
        }
        context.setFillColor(accent.withAlphaComponent(0.07).cgColor)
        context.addPath(outlines)
        context.fillPath()
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(2.25)
        context.addPath(outlines)
        context.strokePath()
        context.setStrokeColor(accent.withAlphaComponent(0.62).cgColor)
        context.setLineWidth(1)
        context.addPath(outlines)
        context.strokePath()

        if let pickBand {
            let bandRect = g.view(pickBand)
            let cr = min(6, min(bandRect.width, bandRect.height) * 0.2)
            let bandPath = CGPath(roundedRect: bandRect, cornerWidth: cr, cornerHeight: cr, transform: nil)
            context.saveGState()
            context.setFillColor(accent.withAlphaComponent(0.11).cgColor)
            context.addPath(bandPath)
            context.fillPath()
            context.setStrokeColor(accent.cgColor)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: [6, 4])
            context.addPath(bandPath)
            context.strokePath()
            context.restoreGState()
        }
        for picked in pickedRects {
            drawPickHighlight(picked, covering: true, wordMode: pickWord, g, in: context)
        }
        if let pickHit {
            drawPickHighlight(pickHit.rect, covering: pickHit.covering, wordMode: pickWord, g, in: context)
        }
    }

    private func drawPickHighlight(_ rect: CGRect, covering: Bool, wordMode: Bool, _ g: Geometry, in context: CGContext) {
        let highlight = covering ? resolvedAccent : UIColor.systemOrange
        let r = g.view(rect).insetBy(dx: -1, dy: -1)
        let cr = min(6, min(r.width, r.height) * 0.28)
        let path = CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil)
        context.saveGState()
        context.setFillColor(highlight.withAlphaComponent(wordMode ? 0.34 : 0.25).cgColor)
        context.addPath(path)
        context.fillPath()
        context.setStrokeColor(highlight.cgColor)
        context.setLineWidth(wordMode ? 2.5 : 2)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func beginPick(at point: CGPoint, slop: CGFloat) {
        drag = .pick
        pickHit = session.tapTarget(at: point, word: false, slop: slop)
        if pickHit != nil { selectionFeedback.selectionChanged() }
        pickTimer?.cancel()
        pickTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            guard let self, !Task.isCancelled, case .pick = drag, !hasMoved else { return }
            pickWord = true
            pickHit = session.tapTarget(at: point, word: true, slop: slop)
            if pickHit != nil { mediumImpact.impactOccurred() }
            setNeedsDisplay()
        }
    }

    private func drawLoupe(at p: CGPoint, _ g: Geometry, in context: CGContext) {
        let diameter: CGFloat = 112
        let radius = diameter / 2
        let margin: CGFloat = 10
        let topLimit = safeAreaInsets.top + margin + radius
        let bottomLimit = bounds.height - safeAreaInsets.bottom - margin - radius
        let minX = margin + radius
        let maxX = max(minX, bounds.width - margin - radius)

        let center: CGPoint
        let above = p.y - 82
        if above >= topLimit {
            center = CGPoint(x: min(max(minX, p.x), maxX), y: above)
        } else {
            // Near the top edge: shift laterally away from the touch first so the user's hand never blocks it.
            let sideShift: CGFloat = p.x < bounds.midX ? 86 : -86
            let lateralX = p.x + sideShift
            if lateralX >= minX && lateralX <= maxX {
                center = CGPoint(x: lateralX, y: min(max(topLimit, p.y), max(topLimit, bottomLimit)))
            } else {
                center = CGPoint(x: min(max(minX, p.x), maxX),
                                 y: min(max(topLimit, p.y + 82), max(topLimit, bottomLimit)))
            }
        }
        let ring = CGRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter)
        let accent = resolvedAccent

        // Floating glass shadow outside the clip.
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 6), blur: 16,
                          color: UIColor.black.withAlphaComponent(0.32).cgColor)
        context.setFillColor(UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor)
        context.fillEllipse(in: ring)
        context.restoreGState()

        // Magnified canvas inside the glass ring.
        context.saveGState()
        context.addEllipse(in: ring)
        context.clip()
        context.interpolationQuality = .high
        context.setFillColor(UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor)
        context.fill(ring)
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 2.2, y: 2.2)
        context.translateBy(x: -p.x, y: -p.y)
        drawCanvas(g, in: context)
        drawLoupeGuides(g, magnification: 2.2, in: context)
        context.restoreGState()

        // Crisp multi-ring glass bezel & open-center high-contrast crosshair.
        context.saveGState()
        context.setStrokeColor(UIColor.black.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(0.75)
        context.strokeEllipse(in: ring.insetBy(dx: 3.25, dy: 3.25))

        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(3)
        context.strokeEllipse(in: ring.insetBy(dx: 1.5, dy: 1.5))

        context.setStrokeColor(accent.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(1)
        context.strokeEllipse(in: ring.insetBy(dx: 0.5, dy: 0.5))

        let gap: CGFloat = 3
        let arm: CGFloat = 10
        let drawCross = {
            context.move(to: center.offset(x: -arm)); context.addLine(to: center.offset(x: -gap))
            context.move(to: center.offset(x: gap)); context.addLine(to: center.offset(x: arm))
            context.move(to: center.offset(y: -arm)); context.addLine(to: center.offset(y: -gap))
            context.move(to: center.offset(y: gap)); context.addLine(to: center.offset(y: arm))
            context.strokePath()
        }
        context.setLineCap(.round)
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.8).cgColor)
        context.setLineWidth(3)
        drawCross()
        context.setStrokeColor(accent.cgColor)
        context.setLineWidth(1.5)
        drawCross()
        context.restoreGState()
    }

    /// The crop edge or selection outline, hairline thin at the loupe's magnification, so the edge being dragged is
    /// visible under the finger instead of only the image.
    private func drawLoupeGuides(_ g: Geometry, magnification: CGFloat, in context: CGContext) {
        let hairline = 1.5 / magnification
        context.saveGState()
        defer { context.restoreGState() }
        if session.tool == .crop {
            let r = g.view(session.doc.crop)
            context.addRect(g.view(session.sourceBounds))
            context.addRect(r)
            context.setFillColor(UIColor.black.withAlphaComponent(0.5).cgColor)
            context.fillPath(using: .evenOdd)
            context.setStrokeColor(UIColor.white.cgColor)
            context.setLineWidth(hairline)
            context.stroke(r)
        } else if session.tool == .select, let mark = session.selected, !mark.isLiney {
            let box = corners(of: mark.unrotatedBounds).map { g.view($0.applying(mark.rotationTransform)) }
            context.setLineJoin(.round)
            context.setStrokeColor(resolvedAccent.cgColor)
            context.setLineWidth(hairline)
            context.addLines(between: box)
            context.closePath()
            context.strokePath()
        }
    }

    // MARK: - Handles & Hit-Testing

    private func corners(of rect: CGRect) -> [CGPoint] {
        [rect.origin, CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
         CGPoint(x: rect.minX, y: rect.maxY)]
    }

    private func handles(for mark: Mark, _ g: Geometry) -> [(Handle, CGPoint)] {
        var handles: [(Handle, CGPoint)] = []
        let r = mark.unrotatedBounds, transform = mark.rotationTransform
        if mark.isBoxy {
            handles = corners(of: r).map { (.corner($0), g.view($0.applying(transform))) }
        } else if mark.isLiney {
            handles = [(.point(0), g.view(mark.a)), (.point(1), g.view(mark.b))]
            if mark.kind == .arrow { handles.append((.point(2), g.view(mark.bendHandle))) }
        } else if mark.kind == .text || mark.kind == .step {
            let p = CGPoint(x: r.maxX, y: r.maxY).applying(transform)
            handles = [(.size, g.view(p))]
        }
        if mark.canRotate {
            let p = CGPoint(x: r.midX, y: r.minY - 34 * g.pixelsPerPoint).applying(transform)
            handles.append((.rotate, g.view(p)))
        }
        return handles
    }

    private func cropHandles(for rect: CGRect, _ g: Geometry) -> [(Handle, CGPoint)] {
        var result: [(Handle, CGPoint)] = corners(of: rect).map { (.corner($0), g.view($0)) }
        let viewRect = g.view(rect)
        if viewRect.width >= 56 {
            result.append((.edge(.top), g.view(CGPoint(x: rect.midX, y: rect.minY))))
            result.append((.edge(.bottom), g.view(CGPoint(x: rect.midX, y: rect.maxY))))
        }
        if viewRect.height >= 56 {
            result.append((.edge(.left), g.view(CGPoint(x: rect.minX, y: rect.midY))))
            result.append((.edge(.right), g.view(CGPoint(x: rect.maxX, y: rect.midY))))
        }
        return result
    }

    private func near(_ point: CGPoint, handles: [(Handle, CGPoint)], radius: CGFloat = handleHitRadius) -> Handle? {
        handles.map { ($0.0, $0.1.distance(to: point)) }
            .filter { $0.1 <= radius }
            .min { $0.1 < $1.1 }?.0
    }

    private func clamped(_ p: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX), y: min(max(p.y, rect.minY), rect.maxY))
    }

    private var minCropSide: CGFloat {
        let s = session.sourceBounds
        return max(8, min(24, min(s.width, s.height) * 0.25))
    }

    // MARK: - Touch Handling

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard acceptsInput, !isCameraGestureActive else { return }
        let activeTouchCount = event?.allTouches?.filter({ $0.phase != .ended && $0.phase != .cancelled }).count ?? touches.count
        guard touch == nil, touches.count == 1, let touch = touches.first, activeTouchCount == 1 else {
            stopDrag(cancelled: true)
            return
        }

        stopCameraAnimation()
        becomeFirstResponder()
        lightImpact.prepare()
        selectionFeedback.prepare()

        let g = geometry, position = touch.location(in: self), p = g.source(position)
        let inImage = session.doc.crop.contains(p)
        let nearImage = session.doc.crop.insetBy(dx: -16 * g.pixelsPerPoint, dy: -16 * g.pixelsPerPoint).contains(p)

        selectionBeforeDrag = session.selection
        pendingDeselect = false
        tappedAlreadySelected = false
        activeHandle = nil
        lastSnappedRotation = nil
        wasShapeSnapped = false
        wasCropEdgeSnapped = false
        rotatingBadge = nil

        switch session.tool {
        case .select:
            if let mark = session.selected, let handle = near(position, handles: handles(for: mark, g)) {
                drag = .handle(mark, handle)
                activeHandle = handle
                lightImpact.impactOccurred()
            } else if nearImage {
                let slop = 16 * g.pixelsPerPoint
                let hits = session.doc.marks.reversed().filter {
                    $0.hit(p, slop: slop, in: (g.layout, g.doc.crop))
                }
                if !hits.isEmpty {
                    if let current = session.selected, hits.contains(where: { $0.id == current.id }) {
                        // Keep current selection so dragging moves it right away; cycle on tap-up if overlapping.
                        tappedAlreadySelected = hits.count > 1
                        drag = .move(current)
                    } else {
                        let picked = hits[0]
                        session.selection = picked.id
                        selectionFeedback.selectionChanged()
                        drag = .move(picked)
                    }
                } else if session.selection != nil {
                    // Defer deselection until touch-up so starting a 2-finger pinch never drops selection.
                    pendingDeselect = true
                    self.touch = touch
                    start = p
                }
            } else if session.selection != nil {
                pendingDeselect = true
                self.touch = touch
                start = p
            }
        case .pick:
            if inImage, session.tapTargets != nil {
                mediumImpact.prepare()
                beginPick(at: p, slop: 10 * g.pixelsPerPoint)
            }
        case .crop:
            let rect = session.doc.crop
            let handles = cropHandles(for: rect, g)
            if let handle = near(position, handles: handles) {
                drag = .crop(rect, handle)
                activeHandle = handle
                lightImpact.impactOccurred()
            } else if rect.contains(p) {
                drag = .crop(rect, nil)
            } else if session.sourceBounds.contains(p) {
                drag = .newCrop
            }
        default:
            if inImage, let kind = session.tool.mark {
                let mark = session.mark(kind, at: p)
                drag = .new(mark)
                if kind == .step {
                    mediumImpact.prepare()
                    draft = mark
                }
            }
        }

        if drag != nil {
            self.touch = touch
            start = p
            before = session.doc
        }
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        if pendingDeselect {
            let g = geometry
            let p = g.source(touch.location(in: self))
            if hypot(p.x - start.x, p.y - start.y) >= 4 * g.pixelsPerPoint {
                session.selection = nil
                pendingDeselect = false
                setNeedsDisplay()
            }
            return
        }
        guard let drag else { return }

        let g = geometry, location = touch.location(in: self), p = g.source(location)
        let delta = CGSize(width: p.x - start.x, height: p.y - start.y)
        guard hasMoved || hypot(delta.width, delta.height) >= 3 * g.pixelsPerPoint else { return }
        hasMoved = true

        switch drag {
        case .new(let mark):
            let point = clamped(p, to: session.doc.crop)
            if mark.kind == .step {
                var updated = draft ?? mark
                updated.points = [point]
                draft = updated
                setNeedsDisplay()
                return
            }
            if mark.kind == .text {
                var updated = draft ?? mark
                updated.points = [point]
                draft = updated
                return
            }
            var result = draft ?? mark
            if mark.kind == .pen {
                let samples = event?.coalescedTouches(for: touch) ?? [touch]
                for sample in samples {
                    let next = clamped(g.source(sample.location(in: self)), to: session.doc.crop)
                    if next.distance(to: result.points.last ?? start) >= g.pixelsPerPoint * 0.8 {
                        result.points.append(next)
                    }
                }
            } else if mark.kind == .loupe {
                // A round glass from the middle out.
                let r = point.distance(to: start)
                result.points = [CGPoint(x: start.x - r, y: start.y - r), CGPoint(x: start.x + r, y: start.y + r)]
            } else if mark.kind == .marker {
                result.points = session.swipe(from: start, to: point)
            } else {
                let snap = snapped(point, from: start, kind: mark.kind, g)
                if snap.didSnap && !wasShapeSnapped { selectionFeedback.selectionChanged() }
                wasShapeSnapped = snap.didSnap
                result.points = [start, snap.point]
            }
            draft = result
        case .move(let mark):
            session.replace(mark.moved(by: delta))
            magnifyAt = nil
        case .handle(let mark, let handle):
            session.replace(resize(mark, handle: handle, at: p, g))
            switch handle {
            case .corner, .point(0), .point(1):
                magnifyAt = location
            case .rotate, .size, .point:
                magnifyAt = nil
            case .edge:
                magnifyAt = location
            }
        case .crop(let rect, .corner(let corner)):
            let other = CGPoint(x: 2 * rect.midX - corner.x, y: 2 * rect.midY - corner.y)
            updateCrop(from: other, to: p)
            magnifyAt = location
        case .crop(let rect, .edge(let edge)):
            updateCropEdge(rect, edge: edge, to: p)
            magnifyAt = location
        case .crop(let rect, _):
            let bounds = session.sourceBounds
            let x = min(max(rect.minX + delta.width, bounds.minX), bounds.maxX - rect.width)
            let y = min(max(rect.minY + delta.height, bounds.minY), bounds.maxY - rect.height)
            session.doc.crop.origin = CGPoint(x: x, y: y)
            magnifyAt = nil
        case .newCrop:
            updateCrop(from: start, to: p)
            magnifyAt = location
        case .pick:
            pickTimer?.cancel()
            pickTimer = nil
            pickHit = nil
            let inset = -4 * g.pixelsPerPoint
            let band = Mark(.rect, [start, clamped(p, to: session.doc.crop)]).rect
                .insetBy(dx: inset, dy: inset).intersection(session.doc.crop)
            pickBand = band
            let nextPicked = session.tapTargets(in: band, words: pickWord)
            if nextPicked.count != pickedRects.count {
                selectionFeedback.selectionChanged()
            }
            pickedRects = nextPicked
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch, touches.contains(touch) { stopDrag(cancelled: false) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch, touches.contains(touch) { stopDrag(cancelled: true) }
    }

    private func stopDrag(cancelled: Bool) {
        let wasPendingDeselect = pendingDeselect
        let savedSelection = selectionBeforeDrag
        let currentDrag = drag
        let moved = hasMoved
        let cycleTap = tappedAlreadySelected
        let currentStart = start
        let savedBefore = before
        let currentDraft = draft
        let currentPickHit = pickHit
        let currentPickedRects = pickedRects

        defer {
            touch = nil
            drag = nil
            activeHandle = nil
            hasMoved = false
            before = nil
            selectionBeforeDrag = nil
            pendingDeselect = false
            tappedAlreadySelected = false
            draft = nil
            magnifyAt = nil
            rotatingBadge = nil
            lastSnappedRotation = nil
            wasShapeSnapped = false
            wasCropEdgeSnapped = false
            pickTimer?.cancel()
            pickTimer = nil
            pickWord = false
            pickHit = nil
            pickBand = nil
            pickedRects = []
            requestBaseRender()
            setNeedsDisplay()
        }

        if wasPendingDeselect {
            if !cancelled { session.selection = nil }
            return
        }

        guard let savedBefore else {
            if cancelled, let savedSelection, session.tool == .select {
                session.selection = savedSelection
            }
            return
        }

        if cancelled {
            if session.doc != savedBefore { session.doc = savedBefore }
            if session.tool == .select { session.selection = savedSelection }
            return
        }

        if case .pick = currentDrag {
            if moved {
                if !currentPickedRects.isEmpty {
                    session.applyTapTargets(currentPickedRects)
                    lightImpact.impactOccurred()
                }
            } else if let currentPickHit {
                session.applyTapTarget(currentPickHit)
                lightImpact.impactOccurred()
            }
            return
        }

        // Single-tap cycling through overlapping marks in Select mode.
        if !moved, cycleTap, case .move(let mark) = currentDrag {
            let g = geometry
            let hits = session.doc.marks.reversed().filter {
                $0.hit(currentStart, slop: 16 * g.pixelsPerPoint, in: (g.layout, g.doc.crop))
            }
            if let idx = hits.firstIndex(where: { $0.id == mark.id }), hits.count > 1 {
                session.selection = hits[(idx + 1) % hits.count].id
                selectionFeedback.selectionChanged()
            }
            return
        }

        if case .new(let mark) = currentDrag {
            switch mark.kind {
            case .text:
                let finalMark = currentDraft ?? mark
                lightImpact.impactOccurred()
                session.requestText(finalMark, existing: false)
                return
            case .step:
                let finalMark = currentDraft ?? mark
                session.doc.marks.append(finalMark)
                mediumImpact.impactOccurred()
                session.commit(savedBefore)
                return
            case .pen:
                if var stroke = currentDraft, stroke.points.count > 1 {
                    stroke.points = Mark.smooth(stroke.points, minGap: geometry.pixelsPerPoint * 0.6)
                    session.doc.marks.append(stroke)
                } else if !moved {
                    session.doc.marks.append(mark)
                }
                session.commit(savedBefore)
                return
            case .loupe:
                let glass = currentDraft ?? session.magnifier(mark, around: currentStart)
                guard !glass.rect.isEmpty else { return }
                session.doc.marks.append(glass)
                lightImpact.impactOccurred()
                session.commit(savedBefore)
                return
            default:
                if let finalMark = currentDraft, finalMark.points.count > 1 {
                    if finalMark.isBoxy && finalMark.rect.isEmpty { return }
                    session.doc.marks.append(finalMark)
                }
                session.commit(savedBefore)
                return
            }
        }

        session.commit(savedBefore)
    }

    // MARK: - Double Tap

    @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let g = geometry
        let location = recognizer.location(in: self)
        let point = g.source(location)

        // Double-tapping a text mark in Select mode opens text editing.
        if session.tool == .select {
            let slop = 12 * g.pixelsPerPoint
            if let selected = session.selected, selected.kind == .text,
               selected.hit(point, slop: slop, in: (g.layout, g.doc.crop)) {
                stopDrag(cancelled: true)
                lightImpact.impactOccurred()
                session.requestText(selected, existing: true)
                return
            }
            if let text = session.doc.marks.reversed().first(where: {
                $0.kind == .text && $0.hit(point, slop: slop, in: (g.layout, g.doc.crop))
            }) {
                stopDrag(cancelled: true)
                session.selection = text.id
                lightImpact.impactOccurred()
                session.requestText(text, existing: true)
                return
            }
        }

        // Otherwise smoothly toggle zoom between fitted (1×) and 2.2× centered on the tap point.
        stopDrag(cancelled: true)
        if zoom > 1.06 || hypot(offset.x, offset.y) > 4 {
            resetCamera(animated: true, haptic: true)
        } else {
            let targetZoom = Self.doubleTapZoomScale
            let targetOffset = zoomedOffset(for: targetZoom, centeredAt: location, layout: g.layout)
            lightImpact.impactOccurred()
            animateCamera(toZoom: targetZoom, offset: targetOffset)
        }
    }

    @objc private func twoFingerFitTapped() {
        resetCamera(animated: true, haptic: true)
    }

    // MARK: - Crop Geometry

    private func updateCrop(from anchor: CGPoint, to point: CGPoint) {
        let bounds = session.sourceBounds
        let minSide = minCropSide
        var p = clamped(point, to: bounds)
        if let ratio = session.cropAspect.ratio {
            let dx = p.x - anchor.x
            let dy = p.y - anchor.y
            let sx: CGFloat = dx < 0 ? -1 : 1
            let sy: CGFloat = dy < 0 ? -1 : 1
            let availX = sx < 0 ? anchor.x - bounds.minX : bounds.maxX - anchor.x
            let availY = sy < 0 ? anchor.y - bounds.minY : bounds.maxY - anchor.y
            let maxW = min(availX, availY * ratio)
            let minW = max(minSide, minSide * ratio)
            guard maxW >= minW else { return }
            // Project onto the aspect ray so dragging mostly horizontally or vertically never collapses the box.
            let t = (abs(dx) * ratio + abs(dy)) / (ratio * ratio + 1)
            let width = min(max(t * ratio, minW), maxW)
            p = anchor.offset(x: sx * width, y: sy * width / ratio)
        }
        let rect = Mark(.rect, [anchor, p]).rect
        guard rect.width >= minSide && rect.height >= minSide else { return }
        let hitEdge = abs(rect.minX - bounds.minX) < 1 || abs(rect.maxX - bounds.maxX) < 1
            || abs(rect.minY - bounds.minY) < 1 || abs(rect.maxY - bounds.maxY) < 1
        if hitEdge && !wasCropEdgeSnapped { selectionFeedback.selectionChanged() }
        wasCropEdgeSnapped = hitEdge
        session.doc.crop = rect
    }

    private func updateCropEdge(_ rect: CGRect, edge: CropEdge, to point: CGPoint) {
        let bounds = session.sourceBounds
        let minSide = minCropSide
        let p = clamped(point, to: bounds)
        let next: CGRect

        if let ratio = session.cropAspect.ratio {
            switch edge {
            case .top, .bottom:
                let anchorY = edge == .top ? rect.maxY : rect.minY
                let rawH = edge == .top ? anchorY - p.y : p.y - anchorY
                let maxHFromWidth = bounds.width / ratio
                let maxHFromY = edge == .top ? anchorY - bounds.minY : bounds.maxY - anchorY
                let minH = max(minSide, minSide / ratio)
                let maxH = min(maxHFromWidth, maxHFromY)
                guard maxH >= minH else { return }
                let h = min(max(rawH, minH), maxH)
                let w = h * ratio
                let x = min(max(rect.midX - w / 2, bounds.minX), bounds.maxX - w)
                let y = edge == .top ? anchorY - h : anchorY
                next = CGRect(x: x, y: y, width: w, height: h)
            case .left, .right:
                let anchorX = edge == .left ? rect.maxX : rect.minX
                let rawW = edge == .left ? anchorX - p.x : p.x - anchorX
                let maxWFromHeight = bounds.height * ratio
                let maxWFromX = edge == .left ? anchorX - bounds.minX : bounds.maxX - anchorX
                let minW = max(minSide, minSide * ratio)
                let maxW = min(maxWFromHeight, maxWFromX)
                guard maxW >= minW else { return }
                let w = min(max(rawW, minW), maxW)
                let h = w / ratio
                let y = min(max(rect.midY - h / 2, bounds.minY), bounds.maxY - h)
                let x = edge == .left ? anchorX - w : anchorX
                next = CGRect(x: x, y: y, width: w, height: h)
            }
        } else {
            switch edge {
            case .top:
                let minY = min(max(p.y, bounds.minY), rect.maxY - minSide)
                next = CGRect(x: rect.minX, y: minY, width: rect.width, height: rect.maxY - minY)
            case .bottom:
                let maxY = max(min(p.y, bounds.maxY), rect.minY + minSide)
                next = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: maxY - rect.minY)
            case .left:
                let minX = min(max(p.x, bounds.minX), rect.maxX - minSide)
                next = CGRect(x: minX, y: rect.minY, width: rect.maxX - minX, height: rect.height)
            case .right:
                let maxX = max(min(p.x, bounds.maxX), rect.minX + minSide)
                next = CGRect(x: rect.minX, y: rect.minY, width: maxX - rect.minX, height: rect.height)
            }
        }

        let hitEdge = abs(next.minX - bounds.minX) < 1 || abs(next.maxX - bounds.maxX) < 1
            || abs(next.minY - bounds.minY) < 1 || abs(next.maxY - bounds.maxY) < 1
        if hitEdge && !wasCropEdgeSnapped { selectionFeedback.selectionChanged() }
        wasCropEdgeSnapped = hitEdge
        session.doc.crop = next
    }

    // MARK: - Shape Snapping & Resizing

    private func snapped(_ point: CGPoint, from anchor: CGPoint, kind: Mark.Kind, _ g: Geometry,
                         clampToCrop: Bool = true) -> (point: CGPoint, didSnap: Bool) {
        let candidate: CGPoint
        switch kind {
        case .rect, .ellipse, .loupe: candidate = Mark.square(anchor, point)
        case .arrow, .line, .measure: candidate = Mark.snap45(anchor, point)
        default: return (point, false)
        }
        guard candidate.distance(to: point) <= 7 * g.pixelsPerPoint,
              (!clampToCrop || candidate == clamped(candidate, to: session.doc.crop)) else {
            return (point, false)
        }
        return (candidate, true)
    }

    private func resize(_ mark: Mark, handle: Handle, at point: CGPoint, _ g: Geometry) -> Mark {
        var result = mark
        switch handle {
        case .corner(let corner):
            let r = mark.rect, transform = mark.rotationTransform
            let anchor = CGPoint(x: 2 * r.midX - corner.x, y: 2 * r.midY - corner.y)
            let localPoint = point.applying(transform.inverted())
            let snap = snapped(localPoint, from: anchor, kind: mark.kind, g, clampToCrop: false)
            if snap.didSnap && !wasShapeSnapped { selectionFeedback.selectionChanged() }
            wasShapeSnapped = snap.didSnap
            let rect = Mark(.rect, [anchor, snap.point]).rect
            guard rect.width >= 1 && rect.height >= 1 else { return mark }
            let center = CGPoint(x: rect.midX, y: rect.midY), rotated = center.applying(transform)
            let moved = rect.offsetBy(dx: rotated.x - center.x, dy: rotated.y - center.y)
            result.points = [moved.origin, CGPoint(x: moved.maxX, y: moved.maxY)]
        case .point(2):
            let straight = Mark.distance(point, mark.a, mark.b) <= 7 * g.pixelsPerPoint
            if straight && !wasShapeSnapped { selectionFeedback.selectionChanged() }
            wasShapeSnapped = straight
            result.points = straight ? [mark.a, mark.b] : [mark.a, mark.b, point]
        case .point(let index):
            let snap = snapped(point, from: mark.points[1 - index], kind: mark.kind, g, clampToCrop: false)
            if snap.didSnap && !wasShapeSnapped { selectionFeedback.selectionChanged() }
            wasShapeSnapped = snap.didSnap
            result.points[index] = snap.point
        case .rotate:
            let c = mark.rotationCenter
            let delta = atan2(point.y - c.y, point.x - c.x) - atan2(start.y - c.y, start.x - c.x)
            let rawAngle = mark.rotation + delta
            // Snap cleanly to 45° cardinal & diagonal angles (0°, ±45°, ±90°, ±135°, 180°) with crisp haptic.
            let increment = CGFloat.pi / 4
            let nearest = (rawAngle / increment).rounded() * increment
            let snapThreshold = CGFloat.pi * 3.5 / 180
            let snappedNow = abs(rawAngle - nearest) < snapThreshold
            let final = snappedNow ? nearest : rawAngle
            let normalized = atan2(sin(final), cos(final))
            result.rotation = normalized
            if snappedNow {
                let canonical = (normalized / increment).rounded()
                if lastSnappedRotation != canonical {
                    lightImpact.impactOccurred()
                    lastSnappedRotation = canonical
                }
            } else {
                lastSnappedRotation = nil
            }
            let knobSource = CGPoint(x: result.unrotatedBounds.midX,
                                     y: result.unrotatedBounds.minY - 34 * g.pixelsPerPoint)
                .applying(result.rotationTransform)
            let knobView = g.view(knobSource)
            let degrees = normalized * 180 / .pi
            rotatingBadge = (degrees, snappedNow, knobView.offset(y: -26))
        case .size:
            let anchor = mark.kind == .text
                ? mark.unrotatedBounds.origin.applying(mark.rotationTransform)
                : mark.a
            let original = max(1, start.distance(to: anchor))
            let unit = session.inkUnit
            result.size = min(240 * unit, max(4 * unit, mark.size * point.distance(to: anchor) / original))
        case .edge:
            break
        }
        return result
    }

    // MARK: - Camera Spring Animation & Physics

    @objc private func fitCanvas() {
        resetCamera(animated: true, haptic: true)
    }

    private func resetCamera(animated: Bool, haptic: Bool) {
        stopDrag(cancelled: true)
        let alreadyFitted = abs(zoom - 1) < 0.005 && hypot(offset.x, offset.y) < 0.5 && cameraSpring == nil
        if haptic && !alreadyFitted { lightImpact.impactOccurred() }
        if animated && !UIAccessibility.isReduceMotionEnabled && bounds.width > 1 {
            animateCamera(toZoom: 1, offset: .zero)
        } else {
            stopCameraAnimation()
            zoom = 1
            offset = .zero
            updateZoom()
        }
    }

    private func animateCamera(toZoom targetZoom: CGFloat, offset targetOffset: CGPoint,
                               initialVelocity: CGPoint = .zero, omega: CGFloat = 19) {
        if UIAccessibility.isReduceMotionEnabled || bounds.width <= 1 {
            stopCameraAnimation()
            zoom = targetZoom
            offset = targetOffset
            updateZoom()
            return
        }
        let existingVZoom = cameraSpring?.vZoom ?? 0
        let existingVOffset = cameraSpring?.vOffset ?? initialVelocity
        cameraSpring = CameraSpring(targetZoom: targetZoom, targetOffset: targetOffset,
                                    vZoom: existingVZoom, vOffset: existingVOffset, omega: omega)
        startDisplayLinkIfNeeded()
    }

    private func stopCameraAnimation() {
        cameraSpring = nil
        stopDisplayLinkIfIdle()
    }

    private func startDisplayLinkIfNeeded() {
        guard window != nil else { return }
        displayLink?.start()
    }

    private func stopDisplayLinkIfIdle() {
        if cameraSpring == nil && baseFadeProgress >= 1 && !animatingInset {
            displayLink?.stop()
        }
    }

    private func stepAnimations(dt: CFTimeInterval) {
        var needsRedraw = false

        if var spring = cameraSpring {
            let dtF = CGFloat(dt)
            let w = spring.omega
            let decay = exp(-w * dtF)

            // Analytical critically-damped spring: unconditionally stable, zero overshoot.
            func advance(_ value: inout CGFloat, velocity: inout CGFloat, target: CGFloat) {
                let x0 = value - target
                let c = velocity + w * x0
                value = target + (x0 + c * dtF) * decay
                velocity = (velocity - w * c * dtF) * decay
            }

            advance(&zoom, velocity: &spring.vZoom, target: spring.targetZoom)
            advance(&offset.x, velocity: &spring.vOffset.x, target: spring.targetOffset.x)
            advance(&offset.y, velocity: &spring.vOffset.y, target: spring.targetOffset.y)

            let settled = abs(zoom - spring.targetZoom) < 0.001
                && hypot(offset.x - spring.targetOffset.x, offset.y - spring.targetOffset.y) < 0.25
                && abs(spring.vZoom) < 0.01
                && hypot(spring.vOffset.x, spring.vOffset.y) < 2
            if settled {
                zoom = spring.targetZoom
                offset = spring.targetOffset
                cameraSpring = nil
                refreshAccessibility()
            } else {
                cameraSpring = spring
            }
            needsRedraw = true
        }

        if animatingInset {
            // Critically damped, like the camera, at about the sheet's own pace.
            let w: CGFloat = 15, dtF = CGFloat(dt), decay = exp(-w * dtF)
            let x0 = currentBottomInset - bottomInset
            let c = bottomInsetVelocity + w * x0
            currentBottomInset = bottomInset + (x0 + c * dtF) * decay
            bottomInsetVelocity = (bottomInsetVelocity - w * c * dtF) * decay
            if abs(currentBottomInset - bottomInset) < 0.25 && abs(bottomInsetVelocity) < 2 {
                currentBottomInset = bottomInset
                bottomInsetVelocity = 0
                animatingInset = false
            }
            needsRedraw = true
        }

        if baseFadeProgress < 1 {
            baseFadeProgress = min(1, baseFadeProgress + CGFloat(dt) / 0.12)
            if baseFadeProgress >= 1 {
                previousBaseImage = nil
            }
            needsRedraw = true
        }

        if needsRedraw { setNeedsDisplay() }
        stopDisplayLinkIfIdle()
    }

    private func updateZoom() {
        refreshAccessibility()
        setNeedsDisplay()
    }

    private func clampedOffset(_ raw: CGPoint, zoom z: CGFloat, layout: PolishLayout) -> CGPoint {
        let scale = fitScale(for: layout) * z
        let margin: CGFloat = z > 1.001 ? 24 : 0
        let maxX = max(0, (layout.canvas.width * scale - stage.width) / 2 + margin)
        let maxY = max(0, (layout.canvas.height * scale - stage.height) / 2 + margin)
        return CGPoint(x: min(max(-maxX, raw.x), maxX), y: min(max(-maxY, raw.y), maxY))
    }

    private func zoomedOffset(for targetZoom: CGFloat, centeredAt point: CGPoint, layout: PolishLayout) -> CGPoint {
        let center = CGPoint(x: stage.midX + offset.x, y: stage.midY + offset.y)
        let factor = targetZoom / max(0.001, zoom)
        let raw = CGPoint(x: offset.x + (center.x - point.x) * (factor - 1),
                          y: offset.y + (center.y - point.y) * (factor - 1))
        return clampedOffset(raw, zoom: targetZoom, layout: layout)
    }

    private func changeZoom(to target: CGFloat, centeredAt point: CGPoint, animated: Bool = false) {
        let next = min(Self.maxZoom, max(Self.minZoom, target))
        let targetOffset = zoomedOffset(for: next, centeredAt: point, layout: layout(for: activeDoc))
        if animated {
            animateCamera(toZoom: next, offset: targetOffset)
        } else {
            stopCameraAnimation()
            zoom = next
            offset = targetOffset
            updateZoom()
        }
    }

    private func settleCameraAfterGesture(panVelocity: CGPoint = .zero) {
        guard !isPinching, !isPanning else { return }
        let currentLayout = layout(for: activeDoc)

        if zoom < 1.0 {
            lightImpact.impactOccurred()
            animateCamera(toZoom: 1, offset: .zero)
            return
        }

        let targetZoom = min(Self.maxZoom, zoom)
        let glideTau: CGFloat = 0.10
        let projected = CGPoint(
            x: offset.x + max(-1800, min(1800, panVelocity.x)) * glideTau,
            y: offset.y + max(-1800, min(1800, panVelocity.y)) * glideTau
        )
        let clamped = clampedOffset(projected, zoom: targetZoom, layout: currentLayout)
        let needsSettle = abs(targetZoom - zoom) > 0.002 || hypot(clamped.x - offset.x, clamped.y - offset.y) > 0.5
        if needsSettle {
            let clampedV = CGPoint(x: max(-1800, min(1800, panVelocity.x)),
                                   y: max(-1800, min(1800, panVelocity.y)))
            let useGlide = abs(targetZoom - zoom) <= 0.002 && hypot(clampedV.x, clampedV.y) > 40
            animateCamera(toZoom: targetZoom, offset: clamped,
                          initialVelocity: useGlide ? clampedV : .zero,
                          omega: useGlide ? 10 : 19)
        } else {
            refreshAccessibility()
        }
    }

    // MARK: - Pinch & 2-Finger Pan

    @objc private func pinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            isPinching = true
            stopDrag(cancelled: true)
            stopCameraAnimation()
            lightImpact.prepare()
        case .changed:
            // Ignore single-finger lift frames so the zoom anchor never jumps.
            guard recognizer.numberOfTouches >= 2 else {
                recognizer.scale = 1
                return
            }
            let centroid = recognizer.location(in: self)
            let deltaScale = recognizer.scale - 1
            let next: CGFloat
            if zoom < 1 && deltaScale < 0 {
                next = max(0.55, zoom * (1 + deltaScale * 0.35))
            } else if zoom > Self.maxZoom && deltaScale > 0 {
                next = min(Self.maxZoom + 1.5, zoom * (1 + deltaScale * 0.25))
            } else {
                next = min(Self.maxZoom + 1.5, max(0.55, zoom * recognizer.scale))
            }
            let center = CGPoint(x: stage.midX + offset.x, y: stage.midY + offset.y)
            let factor = next / max(0.001, zoom)
            offset.x += (center.x - centroid.x) * (factor - 1)
            offset.y += (center.y - centroid.y) * (factor - 1)
            zoom = next
            recognizer.scale = 1
            setNeedsDisplay()
        case .ended, .cancelled, .failed:
            isPinching = false
            settleCameraAfterGesture()
        default:
            break
        }
    }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began:
            isPanning = true
            stopDrag(cancelled: true)
            stopCameraAnimation()
        case .changed:
            guard recognizer.numberOfTouches >= 2 else {
                recognizer.setTranslation(.zero, in: self)
                return
            }
            let delta = recognizer.translation(in: self)
            let currentLayout = layout(for: activeDoc)
            let scale = fitScale(for: currentLayout) * zoom
            let margin: CGFloat = zoom > 1.001 ? 24 : 0
            let maxX = max(0, (currentLayout.canvas.width * scale - stage.width) / 2 + margin)
            let maxY = max(0, (currentLayout.canvas.height * scale - stage.height) / 2 + margin)
            let movingOutX = (offset.x > maxX && delta.x > 0) || (offset.x < -maxX && delta.x < 0)
            let movingOutY = (offset.y > maxY && delta.y > 0) || (offset.y < -maxY && delta.y < 0)
            let limitX = maxX + 56, limitY = maxY + 56
            offset.x = min(max(-limitX, offset.x + delta.x * (movingOutX ? 0.32 : 1)), limitX)
            offset.y = min(max(-limitY, offset.y + delta.y * (movingOutY ? 0.32 : 1)), limitY)
            recognizer.setTranslation(.zero, in: self)
            setNeedsDisplay()
        case .ended, .cancelled, .failed:
            let velocity = recognizer.state == .ended ? recognizer.velocity(in: self) : .zero
            isPanning = false
            settleCameraAfterGesture(panVelocity: velocity)
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
            || (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === singleFingerDoubleTap else { return true }
        return session.tool != .step && session.tool != .pen && session.tool != .text && session.tool != .pick
    }

    // MARK: - Accessibility

    private func refreshAccessibility() {
        let selected = session.selected
        let key = AccessibilityKey(zoomPercent: Int((zoom * 100).rounded()),
                                   tool: session.tool,
                                   selectedID: selected?.id,
                                   selectedKind: selected?.kind)
        guard key != cachedAccessibility else { return }
        cachedAccessibility = key

        let zoomLabel = "zoom \(key.zoomPercent) percent"
        accessibilityValue = selected.map { mark in
            let name = PolishTool.allCases.first { $0.mark == mark.kind }?.title ?? mark.kind.rawValue
            return "Selected \(name.lowercased()), \(zoomLabel)"
        }
            ?? "\(session.tool.title), \(zoomLabel)"
        var actions = [
            UIAccessibilityCustomAction(name: "Fit to Screen", target: self, selector: #selector(accessibleFit)),
            UIAccessibilityCustomAction(name: "Zoom In", target: self, selector: #selector(accessibleZoomIn)),
            UIAccessibilityCustomAction(name: "Zoom Out", target: self, selector: #selector(accessibleZoomOut))
        ]
        if selected != nil {
            actions.append(UIAccessibilityCustomAction(name: "Delete Selection", target: self, selector: #selector(accessibleDelete)))
        }
        if selected?.kind == .text {
            actions.append(UIAccessibilityCustomAction(name: "Edit Text", target: self, selector: #selector(accessibleEditText)))
        }
        accessibilityCustomActions = actions
    }

    @objc private func accessibleFit() -> Bool { resetCamera(animated: true, haptic: true); return true }
    @objc private func accessibleZoomIn() -> Bool {
        changeZoom(to: zoom * 1.25, centeredAt: stage.center, animated: true)
        return true
    }
    @objc private func accessibleZoomOut() -> Bool {
        changeZoom(to: zoom * 0.8, centeredAt: stage.center, animated: true)
        return true
    }
    @objc private func accessibleDelete() -> Bool { session.deleteSelection(); return true }
    @objc private func accessibleEditText() -> Bool {
        guard let mark = session.selected, mark.kind == .text else { return false }
        session.requestText(mark, existing: true)
        return true
    }

    // MARK: - Keyboard Shortcuts

    override var keyCommands: [UIKeyCommand]? {
        guard acceptsInput else { return [] }
        let tools = PolishTool.allCases.map {
            UIKeyCommand(title: $0.title, action: #selector(toolKey(_:)), input: $0.shortcut, modifierFlags: [])
        }
        return tools + [
            UIKeyCommand(title: "Undo", action: #selector(undoKey), input: "z", modifierFlags: .command),
            UIKeyCommand(title: "Shuffle Background", action: #selector(shuffleKey), input: "s", modifierFlags: []),
            UIKeyCommand(title: "Redo", action: #selector(redoKey), input: "z", modifierFlags: [.command, .shift]),
            UIKeyCommand(title: "Hide Sensitive Info", action: #selector(hideSensitiveKey), input: "r",
                         modifierFlags: [.command, .shift]),
            UIKeyCommand(title: "Copy Text", action: #selector(copyTextKey), input: "c",
                         modifierFlags: [.command, .shift]),
            UIKeyCommand(title: "Copy", action: #selector(copyKey), input: "c", modifierFlags: .command),
            UIKeyCommand(title: "Save", action: #selector(saveKey), input: "s", modifierFlags: .command),
            UIKeyCommand(title: "Apply", action: #selector(applyKey), input: "\r", modifierFlags: []),
            UIKeyCommand(title: "Fit", action: #selector(fitCanvas), input: "0", modifierFlags: .command),
            UIKeyCommand(title: "Zoom in", action: #selector(zoomKey(_:)), input: "=", modifierFlags: .command),
            UIKeyCommand(title: "Zoom out", action: #selector(zoomKey(_:)), input: "-", modifierFlags: .command),
            UIKeyCommand(title: "Delete", action: #selector(deleteKey), input: "\u{8}", modifierFlags: []),
            UIKeyCommand(title: "Select", action: #selector(escapeKey), input: UIKeyCommand.inputEscape, modifierFlags: [])
        ]
    }

    @objc private func toolKey(_ command: UIKeyCommand) {
        if let tool = PolishTool.allCases.first(where: { $0.shortcut == command.input }) {
            session.use(tool == .crop && session.tool == .crop ? .select : tool)
        }
    }

    @objc private func undoKey() { session.undo() }
    @objc private func redoKey() { session.redo() }
    @objc private func shuffleKey() { if session.tool != .crop { session.shuffle() } }
    @objc private func deleteKey() { session.deleteSelection() }
    @objc private func hideSensitiveKey() { onPrivacyAction?(.hide) }
    @objc private func copyTextKey() { onPrivacyAction?(.read) }
    @objc private func copyKey() { onCopy?() }
    @objc private func saveKey() { onSave?() }
    @objc private func applyKey() {
        if session.tool == .crop { session.use(.select) } else { onCopy?() }
    }

    @objc private func escapeKey() {
        if session.selection != nil || session.tool != .select { session.use(.select) } else { onClose?() }
    }

    @objc private func zoomKey(_ command: UIKeyCommand) {
        changeZoom(to: zoom * (command.input == "=" ? 1.25 : 0.8), centeredAt: stage.center, animated: true)
    }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(other.x - x, other.y - y) }
    func offset(x: CGFloat = 0, y: CGFloat = 0) -> CGPoint { CGPoint(x: self.x + x, y: self.y + y) }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
