import SwiftUI
import UIKit

struct PolishCanvas: UIViewRepresentable {
    @ObservedObject var session: PolishSession
    let acceptsInput: Bool
    var showsStylePreview = false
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
        view.update()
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
        var pixelsPerPoint: CGFloat { 1 / (scale * layout.scale) }
    }

    private enum Handle {
        case corner(CGPoint), point(Int), rotate, size
    }

    private enum Drag {
        case new(Mark), move(Mark), handle(Mark, Handle)
        case crop(CGRect, Handle?), newCrop, pick
    }

    private let session: PolishSession
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    var onPrivacyAction: ((PolishPrivacyAction) -> Void)?
    var acceptsInput = true {
        didSet {
            guard acceptsInput != oldValue else { return }
            if acceptsInput, window != nil {
                becomeFirstResponder()
            } else {
                stopDrag(cancelled: true)
                resignFirstResponder()
            }
        }
    }
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var lastTool: PolishTool?
    private var drag: Drag?
    private var hasMoved = false
    private var touch: UITouch?
    private var start = CGPoint.zero
    private var before: PolishDoc?
    private var draft: Mark?
    private var magnifyAt: CGPoint?
    private var pinchCenter: CGPoint?
    private var pickTimer: Task<Void, Never>?
    private var pickWord = false
    private var pickHit: RedactPick.Hit?
    private var pickBand: CGRect?
    private var pickedRects: [CGRect] = []
    private var baseDoc: PolishDoc?
    private var baseImage: CGImage?
    private var stylePreview: (doc: PolishDoc, image: CGImage?)?
    private var styleRender: Task<Void, Never>?
    var showsStylePreview = false {
        didSet {
            if oldValue && !showsStylePreview {
                styleRender?.cancel()
                styleRender = nil
                stylePreview = nil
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
        accessibilityHint = "Pinch to zoom, drag with two fingers to pan, or double-tap with two fingers to fit."
        session.cancelInteraction = { [weak self] in self?.stopDrag(cancelled: true) }
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        addGestureRecognizer(pan)
        let twoFingerFit = UITapGestureRecognizer(target: self, action: #selector(fitCanvas))
        twoFingerFit.numberOfTapsRequired = 2
        twoFingerFit.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerFit)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { nil }
    override var canBecomeFirstResponder: Bool { acceptsInput }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    func update() {
        if let lastTool, (lastTool == .crop) != (session.tool == .crop) { fitCanvas() }
        lastTool = session.tool
        requestStylePreview()
        refreshAccessibility()
        setNeedsDisplay()
    }

    private var geometry: Geometry {
        var doc = session.doc
        if session.tool == .crop {
            doc.crop = session.sourceBounds
            doc.style = PolishPreset.builtIn[0].style
        }
        let layout = PolishLayout(doc: doc)
        let available = bounds.insetBy(dx: 14, dy: 18)
        let fit = max(0.001, min(available.width / layout.canvas.width, available.height / layout.canvas.height))
        let scale = fit * zoom
        return Geometry(doc: doc, layout: layout, scale: scale,
                        origin: CGPoint(x: bounds.midX - layout.canvas.width * scale / 2 + offset.x,
                                        y: bounds.midY - layout.canvas.height * scale / 2 + offset.y))
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let geometry = geometry
        if showsStylePreview {
            if let stylePreview, let preview = stylePreview.image,
               stylePreview.doc.crop == session.doc.crop, stylePreview.doc.marks == session.doc.marks {
                let width = CGFloat(preview.width), height = CGFloat(preview.height)
                let available = bounds.insetBy(dx: 14, dy: 18)
                let scale = min(available.width / width, available.height / height)
                if scale > 0 {
                    let imageRect = CGRect(x: bounds.midX - width * scale / 2, y: bounds.midY - height * scale / 2,
                                           width: width * scale, height: height * scale)
                    PolishRenderer.drawImage(preview, in: imageRect, ctx: context)
                }
            } else if baseDoc == backgroundDocument(for: geometry.doc) {
                drawCanvas(geometry, in: context)
            }
            return
        }
        drawCanvas(geometry, in: context)
        if session.tool == .crop {
            drawCrop(geometry, in: context)
        } else if let mark = session.selected, session.tool == .select {
            drawSelection(mark, geometry, in: context)
        }
        if session.tool == .pick { drawTapTargets(geometry, in: context) }
        if let point = magnifyAt { drawLoupe(at: point, geometry, in: context) }
    }

    /// Render at most one style preview at a time, then catch up to the latest slider value.
    private func requestStylePreview() {
        guard showsStylePreview, styleRender == nil, stylePreview?.doc != session.doc else { return }
        let doc = session.doc, source = session.input.preview
        let units = session.input.originalUnits
        let size = PolishLayout(doc: doc).canvas
        let scale = min(1, 960 / max(size.width, size.height))
        styleRender = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                autoreleasepool { PolishRenderer.render(doc, source: source, scale: scale, originalUnits: units) }
            }.value
            guard let self, !Task.isCancelled else { return }
            stylePreview = (doc, image)
            styleRender = nil
            setNeedsDisplay()
            requestStylePreview()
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
        context.translateBy(x: g.origin.x, y: g.origin.y)
        context.scaleBy(x: g.scale, y: g.scale)
        let canvas = CGRect(origin: .zero, size: g.layout.canvas)
        if session.tool == .crop {
            PolishRenderer.drawImage(session.input.preview, in: canvas, ctx: context)
            MarkPainter.draw(session.doc.marks, doc: g.doc, source: session.input.preview, layout: g.layout,
                             in: context, originalUnits: session.input.originalUnits)
            return
        }

        let base = backgroundDocument(for: g.doc)
        if baseDoc != base {
            baseImage = PolishRenderer.render(base, source: session.input.preview, marks: false,
                                              originalUnits: session.input.originalUnits)
            baseDoc = base
        }
        if let baseImage {
            PolishRenderer.drawImage(baseImage, in: canvas, ctx: context)
        }
        context.addPath(CGPath(roundedRect: g.layout.card, cornerWidth: g.layout.radius, cornerHeight: g.layout.radius, transform: nil))
        context.clip()
        var marks = session.doc.marks
        if let draft { marks.append(draft) }
        MarkPainter.draw(marks, doc: g.doc, source: session.input.preview, layout: g.layout, in: context,
                         originalUnits: session.input.originalUnits)
    }

    private func drawCrop(_ g: Geometry, in context: CGContext) {
        let r = g.view(session.doc.crop)
        let frame = g.view(session.sourceBounds)
        context.saveGState()
        defer { context.restoreGState() }
        context.addRect(frame)
        context.addRect(r)
        context.setFillColor(UIColor.black.withAlphaComponent(0.55).cgColor)
        context.fillPath(using: .evenOdd)
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.8).cgColor)
        context.setLineWidth(1)
        context.stroke(r)
        for third in [1.0 / 3, 2.0 / 3] {
            let x = r.minX + r.width * third, y = r.minY + r.height * third
            context.move(to: CGPoint(x: x, y: r.minY))
            context.addLine(to: CGPoint(x: x, y: r.maxY))
            context.move(to: CGPoint(x: r.minX, y: y))
            context.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        context.strokePath()
        for corner in corners(of: r) { drawHandle(corner, color: .white, in: context) }
    }

    private func drawSelection(_ mark: Mark, _ g: Geometry, in context: CGContext) {
        let color = UIColor.systemBlue
        let box = corners(of: mark.unrotatedBounds).map { g.view($0.applying(mark.rotationTransform)) }
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1.5)
        context.setLineDash(phase: 0, lengths: [4, 3])
        context.addLines(between: box)
        context.closePath()
        context.strokePath()
        context.restoreGState()
        for (handle, point) in handles(for: mark, g) {
            if case .rotate = handle {
                let center = g.view(CGPoint(x: mark.unrotatedBounds.midX, y: mark.unrotatedBounds.minY)
                    .applying(mark.rotationTransform))
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(1.5)
                context.move(to: center)
                context.addLine(to: point)
                context.strokePath()
            }
            drawHandle(point, color: color, in: context)
        }
    }

    private func drawHandle(_ point: CGPoint, color: UIColor, in context: CGContext) {
        let r = CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12)
        context.saveGState()
        context.setFillColor(UIColor.white.cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(2)
        context.fillEllipse(in: r)
        context.strokeEllipse(in: r)
        context.restoreGState()
    }

    private func drawTapTargets(_ g: Geometry, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: g.view(session.doc.crop))
        let accent = UIColor.systemBlue
        let outlines = CGMutablePath()
        let covers = session.doc.marks.filter { $0.kind == .redact }.map(\.rect)
        for target in session.tapTargets ?? [] {
            if !covers.contains(where: { $0.contains(target.rect) }) {
                outlines.addRect(g.view(target.rect).insetBy(dx: -1, dy: -1))
            }
        }
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.55).cgColor)
        context.setLineWidth(2.5)
        context.addPath(outlines)
        context.strokePath()
        context.setStrokeColor(accent.withAlphaComponent(0.68).cgColor)
        context.setLineWidth(1)
        context.addPath(outlines)
        context.strokePath()
        if let pickBand {
            context.setStrokeColor(accent.cgColor)
            context.setLineDash(phase: 0, lengths: [5, 3])
            context.stroke(g.view(pickBand))
            context.setLineDash(phase: 0, lengths: [])
        }
        for picked in pickedRects { drawPickHighlight(picked, covering: true, g, in: context) }
        if let pickHit { drawPickHighlight(pickHit.rect, covering: pickHit.covering, g, in: context) }
    }

    private func drawPickHighlight(_ rect: CGRect, covering: Bool, _ g: Geometry, in context: CGContext) {
        let highlight = covering ? UIColor.systemBlue : UIColor.systemOrange
        let r = g.view(rect)
        context.setFillColor(highlight.withAlphaComponent(0.26).cgColor)
        context.setStrokeColor(highlight.cgColor)
        context.setLineWidth(2)
        context.fill(r)
        context.stroke(r)
    }

    private func beginPick(at point: CGPoint, slop: CGFloat) {
        drag = .pick
        pickHit = session.tapTarget(at: point, word: false, slop: slop)
        pickTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard let self, case .pick = drag, !hasMoved else { return }
            pickWord = true
            pickHit = session.tapTarget(at: point, word: true, slop: slop)
            if pickHit != nil { UISelectionFeedbackGenerator().selectionChanged() }
            setNeedsDisplay()
        }
    }

    private func drawLoupe(at p: CGPoint, _ geometry: Geometry, in context: CGContext) {
        let diameter: CGFloat = 104, radius = diameter / 2
        let above = p.y - 76
        let center = CGPoint(x: min(max(radius + 4, p.x), bounds.width - radius - 4),
                             y: above >= radius + 4 ? above : min(p.y + 76, bounds.height - radius - 4))
        let ring = CGRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter)
        context.saveGState()
        context.addEllipse(in: ring)
        context.clip()
        context.setFillColor(UIColor.secondarySystemBackground.cgColor)
        context.fill(ring)
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 2, y: 2)
        context.translateBy(x: -p.x, y: -p.y)
        drawCanvas(geometry, in: context)
        context.restoreGState()
        context.saveGState()
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(3)
        context.strokeEllipse(in: ring.insetBy(dx: 1.5, dy: 1.5))
        context.setStrokeColor(UIColor.systemBlue.cgColor)
        context.setLineWidth(1.5)
        context.move(to: center.offset(x: -9))
        context.addLine(to: center.offset(x: 9))
        context.move(to: center.offset(y: -9))
        context.addLine(to: center.offset(y: 9))
        context.strokePath()
        context.restoreGState()
    }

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
            let p = CGPoint(x: r.midX, y: r.minY - 32 * g.pixelsPerPoint).applying(transform)
            handles.append((.rotate, g.view(p)))
        }
        return handles
    }

    private func near(_ point: CGPoint, handles: [(Handle, CGPoint)]) -> Handle? {
        handles.map { ($0.0, $0.1.distance(to: point)) }
            .filter { $0.1 <= 22 }
            .min { $0.1 < $1.1 }?.0
    }

    private func clamped(_ p: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX), y: min(max(p.y, rect.minY), rect.maxY))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard acceptsInput else { return }
        guard touch == nil, touches.count == 1, let touch = touches.first,
              event?.allTouches?.filter({ $0.phase != .ended && $0.phase != .cancelled }).count == 1 else {
            stopDrag(cancelled: true)
            return
        }
        becomeFirstResponder()
        let g = geometry, position = touch.location(in: self), p = g.source(position)
        let inImage = session.doc.crop.contains(p)

        switch session.tool {
        case .select:
            if let mark = session.selected, let handle = near(position, handles: handles(for: mark, g)) {
                drag = .handle(mark, handle)
            } else if inImage, let mark = session.doc.marks.reversed().first(where: {
                $0.hit(p, slop: 14 * g.pixelsPerPoint, in: (g.layout, g.doc.crop))
            }) {
                session.selection = mark.id
                drag = .move(mark)
            } else {
                session.selection = nil
            }
        case .pick:
            if inImage, session.tapTargets != nil { beginPick(at: p, slop: 8 * g.pixelsPerPoint) }
        case .crop:
            let rect = session.doc.crop
            let handles = corners(of: rect).map { (Handle.corner($0), g.view($0)) }
            if let handle = near(position, handles: handles) {
                drag = .crop(rect, handle)
            } else if rect.contains(p) {
                drag = .crop(rect, nil)
            } else if session.sourceBounds.contains(p) {
                drag = .newCrop
            }
        default:
            if inImage, let kind = session.tool.mark {
                drag = .new(session.mark(kind, at: p))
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
        guard let touch, touches.contains(touch), let drag else { return }
        let g = geometry, location = touch.location(in: self), p = g.source(location)
        let delta = CGSize(width: p.x - start.x, height: p.y - start.y)
        guard hasMoved || abs(delta.width) + abs(delta.height) >= 3 * g.pixelsPerPoint else { return }
        hasMoved = true

        switch drag {
        case .new(let mark):
            guard mark.kind != .text, mark.kind != .step else { return }
            let point = clamped(p, to: session.doc.crop)
            var result = draft ?? mark
            if mark.kind == .pen {
                let samples = event?.coalescedTouches(for: touch) ?? [touch]
                for sample in samples {
                    let next = clamped(g.source(sample.location(in: self)), to: session.doc.crop)
                    if next.distance(to: result.points.last ?? start) >= g.pixelsPerPoint {
                        result.points.append(next)
                    }
                }
            } else {
                result.points = [start, snapped(point, from: start, kind: mark.kind, g)]
            }
            draft = result
        case .move(let mark):
            session.replace(mark.moved(by: delta))
            magnifyAt = location
        case .handle(let mark, let handle):
            session.replace(resize(mark, handle: handle, at: p, g))
            magnifyAt = location
        case .crop(let rect, .corner(let corner)):
            let other = CGPoint(x: 2 * rect.midX - corner.x, y: 2 * rect.midY - corner.y)
            updateCrop(from: other, to: p)
            magnifyAt = location
        case .crop(let rect, _):
            let x = min(max(rect.minX + delta.width, 0), session.sourceBounds.width - rect.width)
            let y = min(max(rect.minY + delta.height, 0), session.sourceBounds.height - rect.height)
            session.doc.crop.origin = CGPoint(x: x, y: y)
            magnifyAt = location
        case .newCrop:
            updateCrop(from: start, to: p)
            magnifyAt = location
        case .pick:
            pickTimer?.cancel()
            pickHit = nil
            let inset = -4 * g.pixelsPerPoint
            let band = Mark(.rect, [start, clamped(p, to: session.doc.crop)]).rect
                .insetBy(dx: inset, dy: inset).intersection(session.doc.crop)
            pickBand = band
            pickedRects = session.tapTargets(in: band, words: pickWord)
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
        defer {
            touch = nil
            drag = nil
            hasMoved = false
            before = nil
            draft = nil
            magnifyAt = nil
            pickTimer?.cancel()
            pickTimer = nil
            pickWord = false
            pickHit = nil
            pickBand = nil
            pickedRects = []
            setNeedsDisplay()
        }
        guard let before else { return }
        if cancelled {
            if session.doc != before { session.doc = before }
            return
        }
        if case .pick = drag {
            if hasMoved {
                session.applyTapTargets(pickedRects)
            } else if let pickHit {
                session.applyTapTarget(pickHit)
            }
            return
        }
        if var draft, draft.points.count > 1 {
            if draft.isBoxy && draft.rect.isEmpty { return }
            if draft.kind == .pen { draft.points = Mark.smooth(draft.points, minGap: geometry.pixelsPerPoint * 0.6) }
            session.doc.marks.append(draft)
        } else if !hasMoved, case .new(let mark) = drag {
            switch mark.kind {
            case .text: session.requestText(mark, existing: false)
            case .step, .pen: session.doc.marks.append(mark)
            default: break
            }
        }
        session.commit(before)
    }

    @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = geometry.source(recognizer.location(in: self))
        if session.tool == .select, session.doc.crop.contains(point),
           let text = session.selected, text.kind == .text, text.hit(point, slop: 0) {
            session.requestText(text, existing: true)
        } else {
            fitCanvas()
        }
    }

    private func updateCrop(from anchor: CGPoint, to point: CGPoint) {
        var p = clamped(point, to: session.sourceBounds)
        if let ratio = session.cropAspect.ratio {
            let dx = p.x - anchor.x, dy = p.y - anchor.y
            let width = min(abs(dx), abs(dy) * ratio)
            p = anchor.offset(x: (dx < 0 ? -1 : 1) * width, y: (dy < 0 ? -1 : 1) * width / ratio)
        }
        let rect = Mark(.rect, [anchor, p]).rect
        if rect.width >= 2 && rect.height >= 2 { session.doc.crop = rect }
    }

    private func snapped(_ point: CGPoint, from anchor: CGPoint, kind: Mark.Kind, _ g: Geometry) -> CGPoint {
        let candidate: CGPoint
        switch kind {
        case .rect, .ellipse: candidate = Mark.square(anchor, point)
        case .arrow, .line, .measure: candidate = Mark.snap45(anchor, point)
        default: return point
        }
        guard candidate.distance(to: point) <= 6 * g.pixelsPerPoint,
              candidate == clamped(candidate, to: session.doc.crop) else { return point }
        return candidate
    }

    private func resize(_ mark: Mark, handle: Handle, at point: CGPoint, _ g: Geometry) -> Mark {
        var result = mark
        switch handle {
        case .corner(let corner):
            let r = mark.rect, transform = mark.rotationTransform
            let anchor = CGPoint(x: 2 * r.midX - corner.x, y: 2 * r.midY - corner.y)
            let end = snapped(point.applying(transform.inverted()), from: anchor, kind: mark.kind, g)
            let rect = Mark(.rect, [anchor, end]).rect
            guard rect.width >= 1 && rect.height >= 1 else { return mark }
            let center = CGPoint(x: rect.midX, y: rect.midY), rotated = center.applying(transform)
            let moved = rect.offsetBy(dx: rotated.x - center.x, dy: rotated.y - center.y)
            result.points = [moved.origin, CGPoint(x: moved.maxX, y: moved.maxY)]
        case .point(2):
            let straight = Mark.distance(point, mark.a, mark.b) <= 6 * g.pixelsPerPoint
            result.points = straight ? [mark.a, mark.b] : [mark.a, mark.b, point]
        case .point(let index):
            result.points[index] = snapped(point, from: mark.points[1 - index], kind: mark.kind, g)
        case .rotate:
            let c = mark.rotationCenter
            let delta = atan2(point.y - c.y, point.x - c.x) - atan2(start.y - c.y, start.x - c.x)
            let angle = mark.rotation + delta, increment = CGFloat.pi / 12
            let snap = (angle / increment).rounded() * increment
            let final = abs(angle - snap) < .pi / 45 ? snap : angle
            result.rotation = atan2(sin(final), cos(final))
        case .size:
            let anchor = mark.a
            let original = max(1, start.distance(to: anchor))
            let unit = session.inkUnit
            result.size = min(240 * unit, max(4 * unit, mark.size * point.distance(to: anchor) / original))
        }
        return result
    }

    @objc private func fitCanvas() {
        stopDrag(cancelled: true)
        zoom = 1
        offset = .zero
        updateZoom()
    }

    private func updateZoom() {
        refreshAccessibility()
        setNeedsDisplay()
    }

    private func refreshAccessibility() {
        let zoomLabel = "zoom \(Int(zoom * 100)) percent"
        accessibilityValue = session.selected.map { "Selected \($0.kind.rawValue), \(zoomLabel)" }
            ?? "\(session.tool.title), \(zoomLabel)"
        var actions = [
            UIAccessibilityCustomAction(name: "Fit to Screen", target: self, selector: #selector(accessibleFit)),
            UIAccessibilityCustomAction(name: "Zoom In", target: self, selector: #selector(accessibleZoomIn)),
            UIAccessibilityCustomAction(name: "Zoom Out", target: self, selector: #selector(accessibleZoomOut))
        ]
        if session.selected != nil {
            actions.append(UIAccessibilityCustomAction(name: "Delete Selection", target: self, selector: #selector(accessibleDelete)))
        }
        if session.selected?.kind == .text {
            actions.append(UIAccessibilityCustomAction(name: "Edit Text", target: self, selector: #selector(accessibleEditText)))
        }
        accessibilityCustomActions = actions
    }

    @objc private func accessibleFit() -> Bool { fitCanvas(); return true }
    @objc private func accessibleZoomIn() -> Bool { changeZoom(to: zoom * 1.25, centeredAt: bounds.center); return true }
    @objc private func accessibleZoomOut() -> Bool { changeZoom(to: zoom * 0.8, centeredAt: bounds.center); return true }
    @objc private func accessibleDelete() -> Bool { session.deleteSelection(); return true }
    @objc private func accessibleEditText() -> Bool {
        guard let mark = session.selected, mark.kind == .text else { return false }
        session.requestText(mark, existing: true)
        return true
    }

    private func changeZoom(to target: CGFloat, centeredAt point: CGPoint) {
        let next = min(8, max(0.25, target))
        let center = CGPoint(x: bounds.midX + offset.x, y: bounds.midY + offset.y)
        let factor = next / zoom
        offset.x += (center.x - point.x) * (factor - 1)
        offset.y += (center.y - point.y) * (factor - 1)
        zoom = next
        clampPan()
    }

    private func clampPan() {
        let g = geometry
        let maxX = max(0, (g.layout.canvas.width * g.scale - bounds.width) / 2) + 28
        let maxY = max(0, (g.layout.canvas.height * g.scale - bounds.height) / 2) + 28
        offset.x = min(max(-maxX, offset.x), maxX)
        offset.y = min(max(-maxY, offset.y), maxY)
        updateZoom()
    }

    @objc private func pinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            stopDrag(cancelled: true)
            pinchCenter = recognizer.location(in: self)
        case .changed:
            changeZoom(to: zoom * recognizer.scale, centeredAt: pinchCenter ?? bounds.center)
            recognizer.scale = 1
        default:
            pinchCenter = nil
        }
    }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
        if recognizer.state == .began { stopDrag(cancelled: true) }
        guard recognizer.state == .changed else { return }
        let delta = recognizer.translation(in: self)
        offset = offset.offset(x: delta.x, y: delta.y)
        if let pinchCenter { self.pinchCenter = pinchCenter.offset(x: delta.x, y: delta.y) }
        recognizer.setTranslation(.zero, in: self)
        clampPan()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
            || (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer is UITapGestureRecognizer else { return true }
        return session.tool != .step && session.tool != .pen && session.tool != .text && session.tool != .pick
    }

    override var keyCommands: [UIKeyCommand]? {
        guard acceptsInput else { return [] }
        let tools = PolishTool.allCases.map {
            UIKeyCommand(title: $0.title, action: #selector(toolKey(_:)), input: $0.shortcut, modifierFlags: [])
        }
        return tools + [
            UIKeyCommand(title: "Undo", action: #selector(undoKey), input: "z", modifierFlags: .command),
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
        changeZoom(to: zoom * (command.input == "=" ? 1.25 : 0.8), centeredAt: bounds.center)
    }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(other.x - x, other.y - y) }
    func offset(x: CGFloat = 0, y: CGFloat = 0) -> CGPoint { CGPoint(x: self.x + x, y: self.y + y) }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
