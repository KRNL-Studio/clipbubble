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
            ("Studio 04, 28 River Road", "Maps"),
            ("Doors at 18:30. Meet me by the west entrance.", "Messages"),
            ("https://example.com/night-shift", "Safari"),
            ("Soundcheck at 16:00", "Calendar"),
            ("Send the set list to Sam", "Reminders"),
            ("#FF5010", "Shortcuts"),
            ("Pick up the posters on the way.", "Notes")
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
