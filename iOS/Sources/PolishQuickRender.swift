import CoreGraphics
import Foundation

enum PolishQuickRender {
    static func png(_ url: URL, using preferences: PolishPreferences) async -> Data? {
        let style = preferences.lastStyle, retina = preferences.retina
        return await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                let rendered: CGImage? = {
                    guard let source = PolishRenderer.load(url) else { return nil }
                    let size = CGSize(width: source.width, height: source.height)
                    let doc = PolishDoc(source: url, size: size, style: style)
                    let scale = PolishRenderer.exportScale(for: style, retina: retina)
                    return PolishRenderer.render(doc, source: source, scale: scale, reuseRedactions: false)
                }()
                return rendered.flatMap(PolishRenderer.png)
            }
        }.value
    }
}
