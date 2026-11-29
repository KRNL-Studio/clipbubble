import AppKit
import QuartzCore
import SwiftUI

// Motion for the bubble's windows. Everything runs on Core Animation or the display's own refresh, so it stays
// smooth on 120 Hz screens, starts from wherever an interrupted animation was, and honours Reduce Motion.

enum Motion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var reducedTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    /// The panel and cards: quick, with only a hint of bounce.
    static let snappy = Animation.spring(response: 0.28, dampingFraction: 0.86)
    /// Small things under the pointer, like hover and press.
    static let touch = Animation.spring(response: 0.22, dampingFraction: 0.72)

    /// A transform that scales by `scale` around `anchor` (a unit point, 0,0 bottom-left) and then moves by `offset`.
    static func transform(_ layer: CALayer, scale: CGFloat, anchor: CGPoint, offset: CGSize = .zero) -> CATransform3D {
        let b = layer.bounds
        // AppKit picks the layer's own anchor point, so pivot around ours relative to it.
        let ax = b.width * (anchor.x - layer.anchorPoint.x), ay = b.height * (anchor.y - layer.anchorPoint.y)
        var t = CATransform3DMakeTranslation(ax + offset.width, ay + offset.height, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -ax, -ay, 0)
    }

    /// Springs `view`'s layer to `to`, starting from where it is on screen right now.
    static func spring(_ view: NSView, to target: CATransform3D, from start: CATransform3D? = nil,
                       stiffness: CGFloat = 420, damping: CGFloat = 32) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let from = start ?? layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard !CATransform3DEqualToTransform(from, target) else { return }
        let a: CABasicAnimation
        if reduced {
            a = CABasicAnimation(keyPath: "transform")
            a.duration = 0.12
            a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        } else {
            let s = CASpringAnimation(keyPath: "transform")
            s.mass = 1
            s.stiffness = stiffness
            s.damping = damping
            s.duration = s.settlingDuration
            a = s
        }
        a.fromValue = from
        a.toValue = target
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        layer.add(a, forKey: "motion")
    }

    /// A window's content grows out of `anchor` while the window fades in. With no `scale` it carries on from
    /// wherever it is, which is how an interrupted fade-out turns around. Reduce Motion keeps only the fade.
    static func appear(_ window: NSWindow, anchor: CGPoint, scale: CGFloat? = 0.94, fade: TimeInterval = 0.14) {
        if let view = window.contentView {
            view.wantsLayer = true
            if reduced || view.layer == nil {
                settle(window)
            } else {
                spring(view, to: CATransform3DIdentity, from: scale.map { transform(view.layer!, scale: $0, anchor: anchor) })
            }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = fade
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    /// The reverse of `appear`. `done` runs once the window is clear, even if Reduce Motion skipped the shrink.
    static func disappear(_ window: NSWindow, anchor: CGPoint, scale: CGFloat = 0.96, duration: TimeInterval = 0.16,
                          done: @escaping () -> Void) {
        if let view = window.contentView, let layer = view.layer, !reduced {
            let a = CABasicAnimation(keyPath: "transform")
            a.fromValue = layer.presentation()?.transform ?? layer.transform
            a.toValue = transform(layer, scale: scale, anchor: anchor)
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: .easeIn)
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            layer.add(a, forKey: "motion")
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: done)
    }

    /// Puts a window's content back at rest, with nothing left animating.
    static func settle(_ window: NSWindow) {
        guard let layer = window.contentView?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "motion")
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// Which corner of a window, placed beside `bubble`, faces it: content grows out of there.
    static func anchor(facing bubble: NSRect, from frame: NSRect) -> CGPoint {
        CGPoint(x: bubble.midX < frame.minX ? 0 : bubble.midX > frame.maxX ? 1 : (bubble.midX - frame.minX) / max(frame.width, 1),
                y: bubble.midY < frame.minY ? 0 : bubble.midY > frame.maxY ? 1 : (bubble.midY - frame.minY) / max(frame.height, 1))
    }
}

/// Moves a window along a spring, frame by frame at the display's refresh rate. Stopping it leaves the window
/// wherever it got to, so a drag can take over halfway.
final class WindowGlide: NSObject {
    private weak var window: NSWindow?
    private var link: CADisplayLink?
    private var target = NSPoint.zero
    private var position = NSPoint.zero   // kept unrounded, so the last fraction of a point still settles
    private var velocity = CGVector.zero
    private var last: CFTimeInterval = 0
    private var done: (() -> Void)?
    private let stiffness: CGFloat, damping: CGFloat

    init(_ window: NSWindow, stiffness: CGFloat = 260, damping: CGFloat = 22) {
        self.window = window
        self.stiffness = stiffness
        self.damping = damping
    }

    var isRunning: Bool { link != nil }

    func move(to point: NSPoint, done: @escaping () -> Void) {
        guard let window else { return done() }
        stop()
        self.done = done
        target = point
        // No screen to time it by, or no motion wanted: just land.
        guard !Motion.reduced, let screen = window.screen ?? NSScreen.main else {
            window.setFrameOrigin(point)
            return finish()
        }
        position = window.frame.origin
        velocity = .zero
        last = 0
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        done = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window else { return stop() }
        let now = link.timestamp
        // Long frames are split so the spring can't blow up after a hitch.
        var dt = last == 0 ? 1.0 / 120 : min(now - last, 1.0 / 20)
        last = now
        var p = position
        while dt > 0 {
            let h = min(dt, 1.0 / 240)
            let ax = stiffness * (target.x - p.x) - damping * velocity.dx
            let ay = stiffness * (target.y - p.y) - damping * velocity.dy
            velocity.dx += ax * h
            velocity.dy += ay * h
            p.x += velocity.dx * h
            p.y += velocity.dy * h
            dt -= h
        }
        position = p
        let resting = hypot(target.x - p.x, target.y - p.y) < 0.5 && hypot(velocity.dx, velocity.dy) < 10
        window.setFrameOrigin(resting ? target : p)
        if resting { finish() }
    }

    private func finish() {
        let done = self.done
        link?.invalidate()
        link = nil
        self.done = nil
        done?()
    }
}

// MARK: - Copied toast

/// "Copied" or "Pasted" beside the bubble for a moment after you pick something, so a pick never feels lost.
final class BubbleToast {
    private let panel = FloatingPanel(size: NSSize(width: 120, height: 30), keyable: false)
    private let state = BubbleToastState()
    private let host: NSHostingView<BubbleToastView>
    private var hideWork: DispatchWorkItem?
    private var anchor = CGPoint(x: 0.5, y: 0.5)
    private var generation = 0

    var isVisible: Bool { panel.isVisible }

    init() {
        panel.appearance = nil
        panel.ignoresMouseEvents = true
        host = NSHostingView(rootView: BubbleToastView(state: state))
        let container = glass(frame: NSRect(origin: .zero, size: panel.frame.size), radius: 15, material: Glass.material)
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container
    }

    /// Shows `text` level with the bubble, on the side facing the middle of the screen.
    func show(_ text: String, symbol: String, beside b: NSRect, in area: NSRect) {
        hideWork?.cancel()
        generation += 1
        state.text = text
        state.symbol = symbol
        host.layoutSubtreeIfNeeded()
        let size = NSSize(width: ceil(host.fittingSize.width), height: 30)
        let right = b.midX > area.midX
        var x = right ? b.minX - size.width + 2 : b.maxX - 2
        x = min(max(x, area.minX + 8), area.maxX - size.width - 8)
        let y = min(max(b.midY - size.height / 2, area.minY + 8), area.maxY - size.height - 8)
        let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
        anchor = Motion.anchor(facing: b, from: frame)
        let wasVisible = panel.isVisible
        panel.setFrame(frame, display: true)
        if !wasVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        Motion.appear(panel, anchor: anchor, scale: wasVisible ? nil : 0.8)
        let generation = self.generation
        hideWork = .onMain(after: 1.1) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.hide()
        }
    }

    func hide(animated: Bool = true) {
        hideWork?.cancel()
        guard panel.isVisible else { return }
        let generation = self.generation
        guard animated else { panel.orderOut(nil); Motion.settle(panel); return }
        Motion.disappear(panel, anchor: anchor, scale: 0.9, duration: 0.2) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.panel.orderOut(nil)
            Motion.settle(self.panel)
        }
    }
}

final class BubbleToastState: ObservableObject {
    @Published var text = ""
    @Published var symbol = "checkmark"
}

struct BubbleToastView: View {
    @ObservedObject var state: BubbleToastState

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.green.gradient))
            Text(state.text).font(.system(size: 12.5, weight: .semibold))
        }
        .padding(.leading, 6).padding(.trailing, 12).frame(height: 30)
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
        .fixedSize()
    }
}
