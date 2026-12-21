import Darwin
import Foundation

/// An action extension shares a small memory budget with its editor and the host's share sheet.
enum PolishActionMemory {
    private static let mib = 1024.0 * 1024
    /// Room left for everything the estimate can't see: the PNG encoder, Core Image's scratch space, the UI.
    private static let headroom = 8 * mib

    /// Peak bytes to export `doc` (in original pixels) from a source of `size` at `scale`.
    static func exportEstimate(_ doc: PolishDoc, size: CGSize, scale: CGFloat) -> Double {
        let layout = PolishLayout(doc: doc, scale: scale)
        let source = rgbaBytes(size)
        let canvas = rgbaBytes(layout.canvas)
        let crop = rgbaBytes(doc.crop.size)
        let hasRedactions = doc.marks.contains { $0.kind == .redact }
        let redactions = hasRedactions ? crop : 0
        // The blurred fill is cut to the canvas before it's rendered, plus about as much again for the blur's passes.
        let blurred = doc.style.background == .blurred ? 2 * canvas : 0
        // A painted background is its own bitmap until it's on the canvas.
        var painting = 0.0
        if case .scene = doc.style.background {
            let shrink = min(1, Backdrop.maxSide / max(1, layout.canvas.width, layout.canvas.height))
            painting = canvas * Double(shrink * shrink)
        }
        // Normalizing orientation can temporarily hold both the decoded and oriented images.
        return max(2 * source, source + 2 * canvas + redactions + blurred + painting)
    }

    static func allowsExport(_ doc: PolishDoc, size: CGSize, retina: Bool) -> Bool {
        allows(exportEstimate(doc, size: size, scale: PolishRenderer.exportScale(for: doc.style, retina: retina)))
    }

    /// The largest scale, up to the one asked for, whose export fits in memory: a big padded or blurred export can
    /// come out smaller instead of failing. Nil when even the source can't be decoded, or the result would be under
    /// half the requested size. A fixed pixel size (an X post) is already small, so it's only ever all or nothing.
    static func exportScale(for doc: PolishDoc, size: CGSize, retina: Bool, budget: Double = currentBudget()) -> CGFloat? {
        let requested = PolishRenderer.exportScale(for: doc.style, retina: retina)
        if allows(exportEstimate(doc, size: size, scale: requested), budget: budget) { return requested }
        guard doc.style.size.pixels == nil else { return nil }
        var scale = requested
        for _ in 0..<3 {
            scale *= 0.8
            if allows(exportEstimate(doc, size: size, scale: scale), budget: budget) { return scale }
        }
        return nil
    }

    static func allowsScan(size: CGSize) -> Bool { allows(3 * rgbaBytes(size)) }

    private static func rgbaBytes(_ size: CGSize) -> Double {
        guard size.width.isFinite, size.height.isFinite else { return .infinity }
        return 4 * Double(max(0, size.width)) * Double(max(0, size.height))
    }

    /// Memory the process can still use, with a margin. The simulator may not report an extension limit.
    static func currentBudget() -> Double {
        let available = Double(os_proc_available_memory())
        return available > 0 ? available * 0.8 : 80 * mib
    }

    static func allows(_ estimate: Double, budget: Double = currentBudget()) -> Bool {
        estimate.isFinite && estimate + headroom <= budget
    }
}
