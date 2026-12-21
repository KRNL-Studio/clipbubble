// Exercise the production views with a disposable copy store. Never run the capture or sync services.
import AppKit
import SwiftUI

let home = FileManager.default.temporaryDirectory.appendingPathComponent("ClipBubble-review-\(UUID())")
setenv("CLIPBUBBLE_HOME", home.path, 1)
setenv("CLIPBUBBLE_DOWNLOADS", home.appendingPathComponent("Downloads").path, 1)
defer { try? FileManager.default.removeItem(at: home) }
isolateTestDefaults()
keepTestsOffscreen()
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
ClipAssets.registerFonts()
precondition(ClipAssets.fonts.allSatisfy { NSFont(name: $0, size: 14) != nil })
let target = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/review")
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
let requested = Set(CommandLine.arguments.dropFirst())
func shot<T: View>(_ name: String, _ view: @autoclosure () -> T, _ width: CGFloat, _ height: CGFloat, settle: Double = 0.20) {
    guard requested.isEmpty || requested.contains(name) || name.hasPrefix("look-") else { return }
    autoreleasepool {
        let bounds = CGRect(x: offscreenX, y: 20, width: width, height: height)
        let w = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view().frame(width: width, height: height))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: bounds.size)
        w.contentView = host
        w.setFrame(bounds, display: true)
        w.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(name + ".png"))
        w.orderOut(nil)
        w.contentView = nil
        w.close()
        print(name)
    }
}
Tier.set(true)
let model = Model(), nav = AppNav()
let browser = HistoryBrowser(model: model)
let printURL = Bundle.main.url(forResource: "KRNLPrint", withExtension: "png")!
let now = Date()
let examples = [
    ("text", "Studio 04, 28 River Road", "Maps"),
    ("text", "https://example.com/night-shift", "Safari"),
    ("file", printURL.path, "Screenshot"),
    ("text", "#FF5010", "Figma"),
    ("text", "Doors at 18:30. Meet me by the west entrance.", "iPhone"),
    ("file", "/Documents/Night Shift · Set list.pdf", "Downloads"),
    ("text", "let preview = history.prefix(3)", "Xcode"),
    ("text", "Pick up the posters on the way.", "Notes"),
    ("text", "Send the set list to Sam", "Reminders"),
    ("text", "#287E70", "Figma"),
    ("text", "A clean copy, ready to paste.", "Notes"),
    ("text", "Press Control Option V to see your clipboard.", "Messages")
]
for (index, row) in examples.enumerated() {
    model.db.insertIfMissing(kind: row.0, text: row.1, source: row.2, hash: sha(row.1),
                             created: now.addingTimeInterval(-Double(index * 134 + 30)))
}
model.reload()
model.reloadRecent()
browser.reload()
func root() -> some View { AppRootView(model: model, nav: nav, history: browser).environmentObject(nav) }
shot("tile", FloatingTile(model: model), 64, 64)
model.unseen = 4
model.pulse = true
shot("tile-count", FloatingTile(model: model), 64, 64)
model.unseen = 0
model.pulse = false
shot("panel", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
model.showingShortcuts = true
shot("shortcuts", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
model.showingShortcuts = false
let peek = NSHostingView(rootView: PeekView(model: model))
shot("peek", PeekView(model: model), PanelMetrics.peekWidth, ceil(peek.fittingSize.height))
let day = now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
let capture = home.appendingPathComponent("Screenshot \(day) at 6.43.19\u{202f}PM.png")
try FileManager.default.copyItem(at: printURL, to: capture)
let sampleFiles = [
    Clip(id: 101, kind: "file", text: capture.path, file: nil, source: "Screenshot", created: now),
    Clip(id: 102, kind: "file", text: "/Downloads/Project_Guide_2026.pdf", file: nil, source: "Downloads", created: now.addingTimeInterval(-21 * 60)),
    Clip(id: 103, kind: "file", text: "/Downloads/Studio-Launch-Artwork-for-December-Announcement.png", file: nil, source: "Downloads", created: now.addingTimeInterval(-28 * 60))
]
for count in 0...3 {
    model.recent = Array(sampleFiles.prefix(count))
    let size = NSHostingView(rootView: PeekView(model: model)).fittingSize
    shot("recent-\(count)", PeekView(model: model), PanelMetrics.peekWidth, ceil(size.height))
}
model.reloadRecent()
model.clips.insert(contentsOf: sampleFiles, at: 0)
model.selection = sampleFiles.first?.id
model.shown += 1
shot("panel-files", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
model.query = "missing"
shot("empty", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
model.query = ""
model.previewing = true
shot("preview", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
model.previewing = false
for page in AppPage.allCases {
    nav.page = page
    shot(page.rawValue, root(), 1020, 660)
}
nav.page = .history
if let doomed = browser.clips.last {
    browser.delete(doomed)
    shot("history-undo", root(), 1020, 660)
    shot("panel-undo", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
    shot("recent-undo", PeekView(model: model), PanelMetrics.peekWidth, PanelMetrics.peekSize(rows: 3).height)
    browser.undoDelete()
}
model.db.saveWords("KRNL print shop\nOrder 48213 is ready to collect at the west entrance", hash: sha(printURL.path))
browser.query = "48213"
model.query = "48213"
shot("history-match", root(), 1020, 400)
shot("panel-match", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
browser.query = ""
model.query = ""
nav.page = .history
browser.selection = browser.clips.first?.id
shot("detail", root(), 1020, 660)
browser.selection = browser.clips.first(where: { $0.polishPath != nil })?.id
shot("narrow", root(), 760, 500)
shot("image-detail", root(), 1020, 660)
browser.selection = nil
UserDefaults.standard.set(true, forKey: "history.grid")
shot("grid", root(), 1020, 660)
browser.query = "west"
shot("grid-match", root(), 1020, 660)
browser.query = ""
UserDefaults.standard.set(false, forKey: "history.grid")
let setup = OnboardingState(isTrusted: { false }, readFolder: { _ in false }, folderURL: { _ in home })
setup.begin()
for step in OnboardingState.Step.allCases {
    shot("setup-\(step.rawValue)", OnboardingView(model: model, state: setup, openAccessibilitySettings: {}, finish: { _ in }), 580, 590)
    if step != .ready { setup.next() }
}
setup.cancel()
let editorShots = ["looks", "markup", "marks", "style-small", "style-Light", "style-Dark", "style-photo"]
if requested.isEmpty || !requested.isDisjoint(with: ["exports", "polish", "redact", "redacted", "effects", "screenshot-card", "adjust", "crop"] + editorShots) {
    let original = MainActor.assumeIsolated {
        let fixture = ImageRenderer(content: SampleReceipt())
        fixture.scale = 2
        return fixture.cgImage!
    }
    let url = home.appendingPathComponent("Receipt.png")
    try PolishRenderer.png(original)!.write(to: url)
    let card = ShotCardState()
    card.url = url
    shot("screenshot-card", ShotCardView(state: card), ShotCard.size.width, ShotCard.size.height)
    let edit = PolishModel(url: url, image: original)
    let canvas = PolishCanvas(frame: .zero)
    canvas.model = edit
    edit.doc.style = .plain
    shot("polish", PolishView(model: edit, canvas: canvas), 1040, 700, settle: 0.4)
    edit.tool = .crop
    shot("crop", PolishView(model: edit, canvas: canvas), 900, 600)
    edit.cancelCrop()
    edit.beginRedacting(original: true)
    let stop = Date().addingTimeInterval(18)
    while edit.findingElements, Date() < stop { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    let targets = edit.elements ?? []
    print("Detected", targets.filter { $0.kind == .text }.count, "lines,", targets.filter { $0.kind == .image }.count, "images")
    print("Pictures", targets.filter { $0.kind == .image }.map(\.rect))
    shot("redact", PolishView(model: edit, canvas: canvas), 1040, 700, settle: 0.45)
    for hit in targets where hit.kind == .text && hit.rect.midY > 470 && hit.rect.minX > 560 {
        _ = edit.pick(at: CGPoint(x: hit.rect.midX, y: hit.rect.midY), word: false)
    }
    if edit.covers.isEmpty, let line = targets.last(where: { $0.kind == .text }) {
        _ = edit.pick(at: CGPoint(x: line.rect.midX, y: line.rect.midY), word: false)
    }
    // Exercise the exact PNG export on a synthetic pass, separate from the editor chrome.
    if requested.isEmpty || requested.contains("exports") {
        guard edit.covers.count == 3 else {
            fatalError("Expected the guest, contact and booking fields on the sample pass. Got \(edit.covers.count) selections.")
        }
        try Data(contentsOf: url).write(to: target.appendingPathComponent("pass-original.png"), options: .atomic)
        let styles: [(String, Mark.Redaction)] = [("ink", .solid), ("paper", .paper), ("match", .match), ("hatch", .hatch)]
        for (name, style) in styles {
            var copy = edit.doc
            for i in copy.marks.indices where copy.marks[i].kind == .redact { copy.marks[i].redaction = style }
            guard let pixels = PolishRenderer.png(copy, retina: true, reuseRedactions: false) else {
                fatalError("Could not export \(name)")
            }
            try pixels.write(to: target.appendingPathComponent("pass-\(name).png"), options: .atomic)
        }
        print("Saved the original and four flattened PNGs.")
    }
    edit.tool = .select
    shot("redacted", PolishView(model: edit, canvas: canvas), 1040, 700, settle: 0.4)
    edit.selection = edit.covers.first?.id
    shot("adjust", PolishView(model: edit, canvas: canvas), 900, 600)
    if let id = edit.selection { edit.update(id) { $0.redaction = .pixelate } }
    shot("effects", PolishView(model: edit, canvas: canvas), 1040, 700)
    // The looks on the pass and on a window full of text, and the marks that read the picture.
    if requested.isEmpty || !requested.isDisjoint(with: editorShots) {
        let window = home.appendingPathComponent("Window.png")
        let source = target.appendingPathComponent("history.png")
        for (kind, file) in [("pass", url), ("window", FileManager.default.fileExists(atPath: source.path) ? source : url)] {
            try? FileManager.default.removeItem(at: window)
            try FileManager.default.copyItem(at: file, to: window)
            guard let image = PolishRenderer.load(window) else { continue }
            let model = PolishModel(url: window, image: image), canvas = PolishCanvas(frame: .zero)
            canvas.model = model
            let view = PolishView(model: model, canvas: canvas)
            for preset in PolishPreset.builtIn where requested.isEmpty || requested.contains("looks") {
                model.apply(preset)
                let name = "look-\(kind)-\(preset.name)"
                let shown = name == "look-pass-Match" || name == "look-window-Glass" || name == "look-window-Peek" || name == "look-pass-None"
                if shown { shot(name, view, 1180, 760, settle: 0.9) }
                try PolishRenderer.png(model.doc)!.write(to: target.appendingPathComponent(name + "-export.png"))
            }
            guard kind == "pass" else { continue }
            model.apply(PolishPreset.match)
            model.showPane(.markup)
            shot("markup", view, 1040, 700, settle: 0.6)
            var line = model.newMark(.marker, at: .zero), glass = model.newMark(.loupe, at: .zero), arrow = model.newMark(.arrow, at: .zero)
            line.points = [CGPoint(x: 590, y: 274), CGPoint(x: 858, y: 324)]
            glass.points = [CGPoint(x: 856, y: 476), CGPoint(x: 1136, y: 756)]
            arrow.points = [CGPoint(x: 560, y: 640), CGPoint(x: 800, y: 620)]
            model.doc.marks = [line, arrow, glass]
            model.selection = glass.id
            shot("marks", view, 1040, 700, settle: 0.6)
            model.selection = nil
            model.showPane(.style)
            shot("style-small", view, 900, 600, settle: 0.6)
            for theme in [ClipAppearance.light, .dark] {
                UserDefaults.standard.set(theme.rawValue, forKey: ClipAppearance.key)
                shot("style-\(theme.rawValue)", view, 1040, 700, settle: 0.6)
            }
            UserDefaults.standard.removeObject(forKey: ClipAppearance.key)
            let pictures = URL(fileURLWithPath: "/System/Library/Desktop Pictures")
            if let photo = try? FileManager.default.contentsOfDirectory(at: pictures, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "heic" }) {
                model.add(photo: photo)
                let stop = Date().addingTimeInterval(8)
                while model.photos.isEmpty, Date() < stop { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                shot("style-photo", view, 1040, 760, settle: 0.6)
            }
        }
    }
}
for theme in [ClipAppearance.light, .dark] {
    UserDefaults.standard.set(theme.rawValue, forKey: ClipAppearance.key)
    shot("history-\(theme.rawValue)", root(), 1020, 660)
    shot("panel-\(theme.rawValue)", PanelView(model: model), PanelMetrics.panel.width, PanelMetrics.panel.height)
}
precondition(strayWindows.isEmpty)
