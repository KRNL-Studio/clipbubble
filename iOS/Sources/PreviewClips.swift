#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// Opt in with -reviewClips YES. The store is process-private and live sync is off.
@MainActor
enum PreviewClips {
    static func add(to db: DB) {
        guard Platform.reviewFixtures else { return }
        let fixture = ImageRenderer(content: SampleReceipt().environment(\.dynamicTypeSize, .large))
        fixture.scale = 3
        if let image = fixture.cgImage, let data = PolishRenderer.png(image) {
            _ = Inbox.savePNG(data, source: "Screenshot")
        }
        for (index, item) in [
            ("The proofs are ready. Meet at the studio at ten?", "Messages"),
            ("https://krnl.studio/clipbubble", "Safari"),
            ("let preview = history.prefix(3)", "Xcode"),
            ("Request two sample prints on warm white stock.", "Notes"),
            ("https://developer.apple.com/design/", "Safari"),
            ("Studio 4 · West entrance", "Maps"),
            ("Order three packs of paper.", "Reminders")
        ].enumerated() {
            db.insertIfMissing(kind: "text", text: item.0, source: item.1, hash: "t:" + sha(item.0),
                               created: Date().addingTimeInterval(-Double(142 * index + 60)))
        }
        if UserDefaults.standard.bool(forKey: "reviewWeek") {
            for (index, item) in [
                ("https://developer.apple.com/documentation/swiftui", "Safari"),
                ("Use the short caption on the back of the print.", "Notes"),
                ("The pickup moved to Friday.", "Mail"),
                ("https://krnl.studio", "Safari"),
                ("Mint ink, uncoated paper", "Messages"),
                ("Check the final run before noon.", "Reminders")
            ].enumerated() {
                db.insertIfMissing(kind: "text", text: item.0, source: item.1, hash: "t:" + sha(item.0),
                                   created: Date().addingTimeInterval(-Double(86400 + 1200 * index)))
            }
        }
    }
}
#endif
