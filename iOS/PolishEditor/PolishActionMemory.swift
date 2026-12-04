import Darwin
import Foundation

/// An action extension shares a small memory budget with its editor and the host's share sheet.
enum PolishActionMemory {
    private static let mib = 1024.0 * 1024

    static func allowsExport(_ doc: PolishDoc, size: CGSize, retina: Bool) -> Bool {
        let scale = PolishRenderer.exportScale(for: doc.style, retina: retina)
        let layout = PolishLayout(doc: doc, scale: scale)
        let source = rgbaBytes(size)
        let canvas = rgbaBytes(layout.canvas)
        let crop = rgbaBytes(doc.crop.size)
        let hasRedactions = doc.marks.contains { $0.kind == .redact }
        let redactions = hasRedactions ? crop : 0
        var blurred = 0.0
        if doc.style.background == .blurred {
            let fit = max(layout.canvas.width / max(1, doc.crop.width), layout.canvas.height / max(1, doc.crop.height))
            blurred = crop * fit * fit
        }
        // Normalizing orientation can temporarily hold both the decoded and oriented images.
        return allows(max(2 * source, source + 2 * canvas + redactions + blurred))
    }

    static func allowsScan(size: CGSize) -> Bool { allows(3 * rgbaBytes(size)) }

    private static func rgbaBytes(_ size: CGSize) -> Double { 4 * Double(size.width) * Double(size.height) }

    private static func allows(_ estimate: Double) -> Bool {
        let available = Double(os_proc_available_memory())
        // The simulator may not report an extension memory limit.
        let budget = available > 0 ? available * 0.8 : 80 * mib
        return estimate.isFinite && estimate + 8 * mib <= budget
    }
}
