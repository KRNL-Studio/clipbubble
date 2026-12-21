import AppKit
import QuartzCore
import SwiftUI

// Motion for the bubble's windows. Everything runs on Core Animation or the display's own refresh, so it stays
// smooth on 120 Hz screens, starts from wherever an interrupted animation was, and honours Reduce Motion.

enum Motion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var reducedTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    static var snappy: Animation { .timingCurve(0.25, 0.72, 0.32, 1, duration: reduced ? 0 : 0.16) }
    static var touch: Animation { .easeOut(duration: reduced ? 0 : 0.09) }

    /// A transform that scales by `scale` around `anchor` (a unit point, 0,0 bottom-left) and then moves by `offset`.
    static func transform(_ layer: CALayer, scale: CGFloat, anchor: CGPoint, offset: CGSize = .zero) -> CATransform3D {
        let b = layer.bounds
        // AppKit picks the layer's own anchor point, so pivot around ours relative to it.
        let ax = b.width * (anchor.x - layer.anchorPoint.x), ay = b.height * (anchor.y - layer.anchorPoint.y)
        var t = CATransform3DMakeTranslation(ax + offset.width, ay + offset.height, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -ax, -ay, 0)
    }

    /// Ease to the target without scaling past it, even when interrupted.
    static func reveal(_ view: NSView, to target: CATransform3D, from start: CATransform3D? = nil,
                       duration: TimeInterval = 0.16) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let from = start ?? layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard !CATransform3DEqualToTransform(from, target) else { return }
        let a = CABasicAnimation(keyPath: "transform")
        a.duration = reduced ? 0 : duration
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.72, 0.32, 1)
        a.fromValue = from
        a.toValue = target
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        layer.add(a, forKey: "motion")
    }

    /// Recent and Quick Search should already be readable when ordered in.
    /// A slight lift at the near edge is independent of window opacity and hit testing.
    static func presentMenu(_ window: FloatingPanel, anchor: CGPoint) {
        let resuming = window.isVisible
        settle(window)
        window.alphaValue = 1
        guard !resuming, !reduced, let view = window.contentView, let layer = view.layer else { return }
        let start = transform(layer, scale: 0.988, anchor: anchor)
        reveal(view, to: CATransform3DIdentity, from: start, duration: 0.085)
    }

    /// A window's content grows out of `anchor` while the window fades in. With no `scale` it carries on from
    /// wherever it is, which is how an interrupted fade-out turns around. Reduce Motion keeps only the fade.
    static func appear(_ window: FloatingPanel, anchor: CGPoint, scale: CGFloat? = 0.94, fade: TimeInterval = 0.14) {
        if let view = window.contentView {
            view.wantsLayer = true
            if reduced || view.layer == nil {
                settle(window)
            } else {
                reveal(view, to: CATransform3DIdentity, from: scale.map { transform(view.layer!, scale: $0, anchor: anchor) })
            }
        }
        window.fade.to(1, over: fade)
    }

    /// The reverse of `appear`. `done` runs once the window is clear, even if Reduce Motion skipped the shrink.
    static func disappear(_ window: FloatingPanel, anchor: CGPoint, scale: CGFloat = 0.96, duration: TimeInterval = 0.16,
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
        window.fade.to(0, over: duration, done: done)
    }

    /// Puts a window's content back at rest, with nothing left animating.
    static func settle(_ window: FloatingPanel) {
        window.fade.cancel()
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

/// AppKit can stop sending animation completions when a display sleeps. Let it draw
/// the fade, but commit the final opacity and window state on the main queue.
final class WindowFade {
    private weak var window: NSWindow?
    private var finish: DispatchWorkItem?

    init(_ window: NSWindow) { self.window = window }

    func cancel() {
        finish?.cancel()
        finish = nil
    }

    func to(_ alpha: CGFloat, over duration: TimeInterval = 0.16, done: (() -> Void)? = nil) {
        cancel()
        guard let window else { return }
        guard duration > 0 else {
            window.alphaValue = alpha
            done?()
            return
        }
        if window.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: alpha == 0 ? .easeIn : .easeOut)
                window.animator().alphaValue = alpha
            }
        }
        finish = .onMain(after: duration) { [weak self] in
            guard let self, let window = self.window else { return }
            self.finish = nil
            window.alphaValue = alpha
            done?()
        }
    }
}

/// Interpolates strictly between the release point and the corner. A second drag can interrupt it.
final class WindowGlide: NSObject {
    private weak var window: NSWindow?
    private var link: CADisplayLink?
    private var target = NSPoint.zero
    private var start = NSPoint.zero
    private var began: CFTimeInterval = 0
    private var done: (() -> Void)?

    init(_ window: NSWindow) { self.window = window }

    static func progress(_ fraction: Double) -> Double {
        let t = min(1, max(0, fraction))
        return 1 - pow(1 - t, 3)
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
        start = window.frame.origin
        began = CACurrentMediaTime()
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        // A display can sleep or disconnect during a drag. A new drag cancels the old link.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self, weak link] in
            guard let self, let link, self.link === link else { return }
            self.window?.setFrameOrigin(self.target)
            self.finish()
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        done = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard link === self.link else { return }
        guard let window else { return stop() }
        let t = Self.progress((link.targetTimestamp - began) / 0.20)
        window.setFrameOrigin(NSPoint(x: start.x + (target.x - start.x) * t,
                                      y: start.y + (target.y - start.y) * t))
        if t == 1 { finish() }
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
        let container = panelContainer(frame: NSRect(origin: .zero, size: panel.frame.size), radius: 8)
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
        Motion.appear(panel, anchor: anchor, scale: wasVisible ? nil : 0.98)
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
                .foregroundStyle(K.mint)
                .frame(width: 18, height: 18)
            Text(state.text).font(.label(12.5)).foregroundStyle(K.chalk)
        }
        .padding(.leading, 7).padding(.trailing, 12).frame(height: 30)
        .background(K.frame)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(K.smoke))
        .fixedSize()
    }
}
