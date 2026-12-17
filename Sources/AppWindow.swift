import AppKit
import Carbon.HIToolbox
import Combine
import SQLite3
import SwiftUI

// MARK: - Pages

enum AppPage: String, CaseIterable, Identifiable {
    case history, general, capture, screenshots, devices, mascot, agents, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .general: return "General"
        case .capture: return "Capture"
        case .screenshots: return "Screenshots"
        case .devices: return "Devices"
        case .mascot: return "Mascot"
        case .agents: return "AI Agents"
        case .about: return "About"
        }
    }

    var blurb: String {
        switch self {
        case .history: return "Everything you copied in the last 7 days."
        case .general: return "The bubble, shortcuts, updates and your history."
        case .capture: return "What ClipBubble saves, and the access it needs."
        case .screenshots: return "Every screenshot you take, ready to paste or share."
        case .devices: return "Your other computers and your iPhone, synced over your own network."
        case .mascot: return "Who lives in the bubble."
        case .agents: return "Let AI agents use your clipboard history."
        case .about: return "ClipBubble, and where to get help."
        }
    }

    var symbol: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .general: return "gearshape.fill"
        case .capture: return "tray.and.arrow.down.fill"
        case .screenshots: return "camera.viewfinder"
        case .devices: return "laptopcomputer.and.iphone"
        case .mascot: return "face.smiling.inverse"
        case .agents: return "sparkles"
        case .about: return "info.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .history: return .blue
        case .general: return .gray
        case .capture: return .teal
        case .screenshots: return .pink
        case .devices: return .green
        case .mascot: return .orange
        case .agents: return .purple
        case .about: return .indigo
        }
    }

    /// The sidebar groups pages under these.
    static let groups: [(String?, [AppPage])] = [
        (nil, [.history]),
        ("Settings", [.general, .capture, .screenshots, .devices]),
        ("Extras", [.mascot, .agents]),
        (nil, [.about]),
    ]
}

final class AppNav: ObservableObject {
    @Published var page: AppPage = .history
    let windowVisibility = CurrentValueSubject<Bool, Never>(false)
    var runSetup: () -> Void = {}

    var sidebarSelection: Binding<AppPage?> {
        Binding(get: { self.page }, set: { self.page = $0 ?? self.page })
    }
}

// MARK: - Window

/// The ClipBubble window: history and settings, like any other Mac app. ClipBubble stays out of the Dock otherwise.
final class AppWindow: NSObject, NSWindowDelegate {
    private static let frameName = "ClipBubbleWindow"
    let model: Model
    let nav = AppNav()
    let history: HistoryBrowser
    let onboarding: OnboardingState
    private(set) var window: NSWindow?
    private var confirmingDirectPair = false
    private var frameBeforeSetup: NSRect?
    private lazy var accessibilityDrag = AccessibilityDragPanelController(state: onboarding) { [weak self] in
        guard let self, let window = self.window else { return }
        self.reveal(window)
    }

    init(model: Model, onboarding: OnboardingState = OnboardingState()) {
        self.model = model
        self.onboarding = onboarding
        history = HistoryBrowser(model: model)
        super.init()
        nav.runSetup = { [weak self] in self?.showSetup() }
    }

    var isVisible: Bool { window?.isVisible ?? false }
    var isConfirmingDirectPair: Bool { confirmingDirectPair }

    func show(_ page: AppPage? = nil) {
        if onboarding.needsSetup || onboarding.isRunning { showSetup(); return }
        if let page { nav.page = page }
        if nav.page == .history { history.reload() }
        reveal(window ?? make())
    }

    func confirmDirectPairing(_ request: DirectPairRequest, decide: @escaping (Bool) -> Void) {
        guard !confirmingDirectPair else { return decide(false) }
        confirmingDirectPair = true
        let alert = NSAlert()
        alert.messageText = "Link with \(request.name)?"
        alert.informativeText = "Confirm this code matches on \(request.name). Your clipboard history from the last 7 days will sync directly over your network."
        alert.addButton(withTitle: "Allow").keyEquivalent = "\r"
        alert.addButton(withTitle: "Decline").keyEquivalent = "\u{1b}"

        let kind = DirectDeviceKind(rawValue: request.os) ?? .macos
        let badge = NSTextField(labelWithString: kind.name)
        badge.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.textColor = .secondaryLabelColor
        let icon = NSImageView(image: NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        let platform = NSStackView(views: [icon, badge])
        platform.alignment = .centerY
        platform.spacing = 6
        let code = NSTextField(labelWithString: request.code)
        code.font = .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
        let accessory = NSStackView(views: [platform, code])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 6
        accessory.frame.size = accessory.fittingSize
        alert.accessoryView = accessory

        let parent = window.flatMap { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil ? $0 : nil }
        let hadWindow = Presence.showing
        let previousApp: NSRunningApplication? = {
            guard !hadWindow, let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return front
        }()
        let expires = ProcessInfo.processInfo.systemUptime + 90
        let timeout = Timer(timeInterval: 90, repeats: false) { [weak panel = alert.window] _ in
            guard let panel else { return }
            if let parent = panel.sheetParent {
                parent.endSheet(panel, returnCode: .cancel)
            } else if NSApp.modalWindow === panel {
                NSApp.stopModal(withCode: .cancel)
            }
        }
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            timeout.invalidate()
            self?.confirmingDirectPair = false
            decide(response == .alertFirstButtonReturn && ProcessInfo.processInfo.systemUptime < expires)
            if !Presence.showing, !hadWindow {
                // Return focus immediately so ClipBubble never stays stuck as a windowless frontmost accessory app.
                DispatchQueue.main.async {
                    guard !Presence.showing, NSApp.modalWindow == nil else { return }
                    if let previousApp, !previousApp.isTerminated {
                        previousApp.activate(options: [])
                    } else if NSApp.isActive {
                        NSApp.deactivate()
                    }
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        RunLoop.main.add(timeout, forMode: .common)
        if let parent {
            alert.beginSheetModal(for: parent, completionHandler: finish)
        } else {
            RunLoop.main.add(timeout, forMode: .modalPanel)
            finish(alert.runModal())
        }
    }

    private func reveal(_ w: NSWindow) {
        Presence.opened(w)
        w.makeKeyAndOrderFront(nil)
        if !nav.windowVisibility.value { nav.windowVisibility.send(true) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func showSetup() {
        let w = window ?? make()
        if !onboarding.isRunning {
            onboarding.begin()
            let setup = NSHostingController(rootView: OnboardingView(model: model, state: onboarding,
                openAccessibilitySettings: { [weak self] in self?.openAccessibilitySettings() },
                finish: { [weak self] in self?.finishSetup(landingOn: $0) }))
            setup.sizingOptions = []
            w.contentViewController = setup
            if !w.styleMask.contains(.fullScreen), let screen = w.screen ?? NSScreen.main {
                frameBeforeSetup = w.frame
                w.setFrameAutosaveName("")
                let area = screen.visibleFrame.insetBy(dx: 10, dy: 10)
                w.minSize = NSSize(width: min(460, area.width), height: min(420, area.height))
                let width = min(580, area.width), height = min(590, area.height)
                w.setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
                                  width: width, height: height), display: true)
            }
        }
        reveal(w)
    }

    private func openAccessibilitySettings() {
        if accessibilityDrag.show(on: window?.screen ?? NSScreen.main) { Access.openAccessibilitySettings() }
    }

    private func finishSetup(landingOn page: AppPage) {
        guard onboarding.isRunning, let w = window else { return }
        onboarding.finish()
        nav.page = page
        restoreMainWindow(w)
        show(page)
    }

    private func cancelSetup() {
        guard onboarding.isRunning, let w = window else { return }
        onboarding.cancel()
        restoreMainWindow(w)
    }

    private func restoreMainWindow(_ w: NSWindow) {
        installMainContent(in: w)
        if let frameBeforeSetup {
            w.minSize = NSSize(width: 760, height: 500)
            w.setFrame(frameBeforeSetup, display: true)
            w.setFrameAutosaveName(Self.frameName)
            self.frameBeforeSetup = nil
        }
    }

    private func installMainContent(in w: NSWindow) {
        w.contentViewController = NSHostingController(rootView: AppRootView(model: model, nav: nav, history: history).environmentObject(nav))
    }

    /// History changed somewhere: the History page follows while it's on screen.
    func historyChanged() {
        guard isVisible, nav.page == .history else { return }
        history.reload()
    }

    func handleKey(_ e: NSEvent) -> NSEvent? {
        guard !onboarding.isRunning, e.window != nil, e.window === window, nav.page == .history else { return e }
        let modifiers = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == [.command, .shift], e.charactersIgnoringModifiers?.lowercased() == "e",
           let clip = history.selected, clip.polishPath != nil {
            model.editInPolish(clip)
            return nil
        }
        let responder = window?.firstResponder
        let typing = responder is NSText || responder is NSTextField
        if modifiers.isEmpty || modifiers == .command, let handled = navigate(e, command: modifiers == .command, typing: typing) {
            return handled ? nil : e
        }
        guard modifiers == .command,
              e.charactersIgnoringModifiers?.lowercased() == "c" else { return e }
        if typing { return e }
        return history.copySelected() ? nil : e
    }

    /// Arrows walk the grid (↑↓ even from the search field, like the panel), ↩ copies, esc steps back out, ⌘⌫ deletes.
    /// Nil means the key isn't one of these and goes on as usual.
    private func navigate(_ e: NSEvent, command: Bool, typing: Bool) -> Bool? {
        switch Int(e.keyCode) {
        case kVK_DownArrow where !command: history.move(history.columns); return true
        case kVK_UpArrow where !command: history.move(-history.columns); return true
        case kVK_RightArrow where !command && !typing: history.move(1); return true
        case kVK_LeftArrow where !command && !typing: history.move(-1); return true
        case kVK_Return where !command, kVK_ANSI_KeypadEnter where !command:
            guard history.selection != nil else { return false }
            return history.copySelected()
        case kVK_Escape where !command:
            if history.selection != nil { history.selection = nil; return true }
            if !history.query.isEmpty { history.query = ""; return true }
            return false
        case kVK_Delete where command && !typing:
            guard let clip = history.selected else { return false }
            history.delete(clip)
            return true
        default: return nil
        }
    }

    private func make() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1020, height: 660),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "ClipBubble"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 760, height: 500)
        w.toolbarStyle = .unified
        installMainContent(in: w)
        w.setContentSize(NSSize(width: 1020, height: 660))
        w.delegate = self
        if !w.setFrameUsingName(Self.frameName) { w.center() }
        w.setFrameAutosaveName(Self.frameName)
        window = w
        return w
    }

    func windowWillClose(_ n: Notification) {
        cancelRecording()
        nav.windowVisibility.send(false)
        cancelSetup()
        if let w = n.object as? NSWindow { Presence.closed(w) }
    }

    func windowDidResignKey(_ n: Notification) { cancelRecording() }
    func windowWillMiniaturize(_ n: Notification) { cancelRecording() }
    func windowDidMiniaturize(_ n: Notification) { nav.windowVisibility.send(false) }
    func windowDidDeminiaturize(_ n: Notification) {
        nav.windowVisibility.send(true)
        if nav.page == .history { history.reload() }
    }

    private func cancelRecording() {
        if model.recordingShortcut { model.recordingShortcut = false }
    }
}

/// ClipBubble shows in the Dock, with a full menu bar, only while one of its windows is open.
enum Presence {
    private static var open = Set<ObjectIdentifier>()
    private static var previousApp: NSRunningApplication?
    static var showing: Bool { !open.isEmpty }

    static func opened(_ w: NSWindow) {
        let first = open.isEmpty
        open.insert(ObjectIdentifier(w))
        guard first else { return }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        NSApp.setActivationPolicy(.regular)
        MainMenu.install(full: true)
    }

    static func closed(_ w: NSWindow) {
        open.remove(ObjectIdentifier(w))
        guard open.isEmpty else { return }
        MainMenu.install(full: false)
        let restore = previousApp
        previousApp = nil
        // Straight after the window goes, or macOS keeps the Dock icon until the next activation,
        // and yield focus so the accessory app doesn't stay frontmost with no key window.
        DispatchQueue.main.async {
            guard open.isEmpty else { return }
            NSApp.setActivationPolicy(.accessory)
            guard NSApp.isActive, NSApp.modalWindow == nil else { return }
            if let restore, !restore.isTerminated {
                restore.activate(options: [])
            } else {
                NSApp.deactivate()
            }
        }
    }
}

/// Edit is always there, because ⌘C/⌘V/⌘A in the panel's search field need it. The app and window menus join only
/// while a window is open: ⌘Q or ⌘W pressed in the panel must not quit ClipBubble or close anything.
enum MainMenu {
    static var openPage: (AppPage) -> Void = { _ in }
    static var runSetup: () -> Void = {}

    static func install(full: Bool) {
        let main = NSMenu()
        if full {
            let app = NSMenu(title: "ClipBubble")
            app.addItem(item("About ClipBubble", #selector(Actions.about), ""))
            app.addItem(.separator())
            app.addItem(item("Settings…", #selector(Actions.settings), ","))
            app.addItem(item("Run Setup…", #selector(Actions.setup), ""))
            app.addItem(.separator())
            app.addItem(item("Quit ClipBubble", #selector(NSApplication.terminate(_:)), "q", target: NSApp))
            main.addItem(holder(app))
        }
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(holder(edit))
        if full {
            let window = NSMenu(title: "Window")
            window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
            main.addItem(holder(window))
            NSApp.windowsMenu = window
        }
        NSApp.mainMenu = main
    }

    private static func holder(_ m: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: m.title, action: nil, keyEquivalent: "")
        i.submenu = m
        return i
    }

    private static func item(_ title: String, _ action: Selector, _ key: String, target: AnyObject? = Actions.shared) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = target
        return i
    }

    final class Actions: NSObject {
        static let shared = Actions()
        @objc func about() { MainMenu.openPage(.about) }
        @objc func settings() { MainMenu.openPage(.general) }
        @objc func setup() { MainMenu.runSetup() }
    }
}

// MARK: - Layout

struct AppRootView: View {
    @ObservedObject var model: Model
    @ObservedObject var nav: AppNav
    let history: HistoryBrowser

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model, nav: nav)
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            Group {
                switch nav.page {
                case .history: HistoryPage(model: model, browser: history)
                case .general: GeneralPage(model: model)
                case .capture: CapturePage(model: model)
                case .screenshots: ScreenshotsPage(model: model)
                case .devices: DevicesPage(model: model)
                case .mascot: MascotPage(model: model)
                case .agents: AgentsPage()
                case .about: AboutPage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .id(nav.page)
            .transition(.opacity)
        }
        .animation(.easeOut(duration: 0.12), value: nav.page)
        .onChange(of: nav.page) { _, p in if p == .history { history.reload() } }
        .onChange(of: model.prefsTick) { history.reload() }
    }
}

struct Sidebar: View {
    @ObservedObject var model: Model
    @ObservedObject private var health = LinkHealth.shared
    @ObservedObject var nav: AppNav
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        VStack(spacing: 0) {
            List(selection: nav.sidebarSelection) {
                ForEach(Array(AppPage.groups.enumerated()), id: \.offset) { _, group in
                    Section {
                        ForEach(group.1) { page in
                            Label {
                                HStack {
                                    Text(page.title)
                                    Spacer()
                                    if page == .devices, let issue = health.issues.first {
                                        Circle().fill(Color.orange).frame(width: 7, height: 7).accessibilityLabel(issue.title)
                                    }
                                    if page == .general, updateAvailable { Circle().fill(Color.accentColor).frame(width: 7, height: 7) }
                                }
                            } icon: {
                                SettingIcon(symbol: page.symbol, tint: page.tint, size: 20)
                            }
                            .tag(page)
                        }
                    } header: {
                        if let title = group.0 { Text(title) }
                    }
                }
            }
            .listStyle(.sidebar)
            status
        }
    }

    private var updateAvailable: Bool { if case .available = updater.state { return true } else { return false } }

    /// How sync is doing, at a glance, under the pages.
    private var status: some View {
        let live = Set(model.linked.map(\.device)).count
        let connecting = !SyncEngine.enabledHosts.isEmpty
        let text = model.syncPaused ? "Sync paused"
            : live > 0 ? "\(live) \(live == 1 ? "device" : "devices") linked"
            : connecting ? "Connecting to your devices…"
            : model.directPeers.isEmpty ? "No devices linked" : "Waiting for linked devices"
        return Button { nav.page = .devices } label: {
            HStack(spacing: 8) {
                Circle().fill(model.syncPaused ? Color.gray : live > 0 ? Color.green : connecting ? Color.orange : Color.gray)
                    .frame(width: 7, height: 7)
                Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - History

/// The History page's own search, filter and selection, so it never fights the panel over them.
final class HistoryBrowser: ObservableObject {
    private static let pageSize = 100
    let model: Model
    @Published private(set) var clips: [Clip] = []
    @Published private(set) var count = 0
    @Published var query = "" { didSet { if query != oldValue { reload(resetPages: true) } } }
    @Published var filter = "all" { didSet { if filter != oldValue { reload(resetPages: true) } } }
    @Published var selection: Int64? { didSet { if selection != oldValue { clearCopyFeedback() } } }
    @Published private(set) var copyFeedback: Bool?
    private var copyFeedbackReset: DispatchWorkItem?
    /// How many cards fit across the grid right now, so ↑ and ↓ move by a whole row. Set by the page as it lays out.
    var columns = 1

    init(model: Model) { self.model = model }

    /// Moves the selection by `delta` cards, starting from the first when nothing is selected.
    func move(_ delta: Int) {
        guard !clips.isEmpty else { return }
        let current = selection.flatMap { id in clips.firstIndex { $0.id == id } }
        let next = current.map { min(max($0 + delta, 0), clips.count - 1) } ?? 0
        guard clips[next].id != selection else { return }
        selection = clips[next].id
        // Close to the end of what's loaded: bring in the next page before the arrow keys run out of cards.
        if next >= clips.count - columns * 2, let last = clips.last { loadMore(after: last.id) }
    }

    var selected: Clip? {
        guard let selection else { return nil }
        return clips.first { $0.id == selection } ?? matchingClips(limit: 1, id: selection)?.first
    }

    func reload(resetPages: Bool = false) {
        model.refreshDeviceNames()
        let limit = resetPages ? Self.pageSize : max(Self.pageSize, clips.count)
        guard let total = matchingCount(), let rows = matchingClips(limit: limit) else { return }
        count = total
        clips = rows
        if selection != nil, selected == nil { selection = nil }
        Thumbs.prewarm(clips.prefix(60))
    }

    func loadMore(after id: Int64) {
        guard let last = clips.last, id == last.id, clips.count < count,
              let rows = matchingClips(limit: Self.pageSize, after: last), let total = matchingCount() else { return }
        count = total
        clips += rows
    }

    private func matchingCount() -> Int? {
        readMatches("count(*)") { s in
            sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : nil
        }
    }

    private func matchingClips(limit: Int, after cursor: Clip? = nil, id: Int64? = nil) -> [Clip]? {
        var tail = ""
        var bindings: [Any?] = []
        if let cursor {
            // The ID breaks ties when several clips share a timestamp.
            tail += " AND (created, id) < (?, ?)"
            bindings += [cursor.created.timeIntervalSince1970, cursor.id]
        }
        if let id {
            tail += " AND id = ?"
            bindings.append(id)
        }
        tail += " ORDER BY created DESC, id DESC LIMIT ?"
        bindings.append(limit)
        return readMatches("id, kind, text, file, source, created, hash, origin, remote, 0", tail: tail, bindings: bindings) { s in
            var clips: [Clip] = []
            var result = sqlite3_step(s)
            while result == SQLITE_ROW {
                clips.append(DB.readClip(s))
                result = sqlite3_step(s)
            }
            return result == SQLITE_DONE ? clips : nil
        }
    }

    /// Apply the same filters to the count, every page and a selection outside the loaded pages.
    private func readMatches<T>(_ columns: String, tail: String = "", bindings: [Any?] = [],
                                read: (OpaquePointer?) -> T?) -> T? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(Paths.db.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 3000)

        let kind = ["text", "image", "file"].contains(filter) ? filter : nil
        let source = ["iphone": "iPhone", "shots": "Screenshot", "downloads": "Downloads"][filter]
        let (whereClause, args) = DB.clipFilter(kind: kind, source: source, query: query)
        let sql = "SELECT \(columns) FROM clips " + whereClause + tail
        guard let statement = DB.prepare(db, sql, args + bindings) else { return nil }
        defer { sqlite3_finalize(statement) }
        return read(statement)
    }

    /// Returns whether the keyboard shortcut had a selected item to copy.
    @discardableResult
    func copySelected() -> Bool {
        guard let clip = selected, !clip.remote else { return false }
        let feedback = model.pick(clip, false)
        clearCopyFeedback()
        copyFeedback = feedback
        copyFeedbackReset = .onMain(after: 1.2) { [weak self] in self?.clearCopyFeedback() }
        return true
    }

    private func clearCopyFeedback() {
        copyFeedbackReset?.cancel()
        copyFeedbackReset = nil
        if copyFeedback != nil { copyFeedback = nil }
    }

    /// Deleting the selected card selects its neighbour, so ⌘⌫ can clear several in a row.
    func delete(_ c: Clip) {
        let wasSelected = selection == c.id
        let index = clips.firstIndex { $0.id == c.id }
        model.db.delete(id: c.id)
        if wasSelected { selection = nil }
        model.reloadRecent()
        reload()
        if wasSelected, let index, !clips.isEmpty { selection = clips[min(index, clips.count - 1)].id }
    }
}

struct HistoryPage: View {
    @ObservedObject var model: Model
    @ObservedObject var browser: HistoryBrowser
    @FocusState private var searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                bar
                Divider()
                content
            }
            if let c = browser.selected {
                Divider()
                HistoryInspector(clip: c, device: model.devices[c.origin], linked: model.linked,
                                 copyFeedback: browser.copyFeedback, polishStatus: model.polishStatus(for: c),
                                 model: model, browser: browser)
                    .frame(width: 280)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Only opening and closing the inspector slides; walking from card to card just swaps its contents.
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.9),
                   value: browser.selection == nil)
        .onAppear { searching = true }
    }

    private var bar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search your history", text: $browser.query).textFieldStyle(.plain).font(.system(size: 14)).focused($searching)
                if !browser.query.isEmpty {
                    Button { browser.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                            .frame(width: 22, height: 22).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help("Clear search  esc").accessibilityLabel("Clear search")
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(Motion.touch, value: browser.query.isEmpty)
            .padding(.leading, 12).padding(.trailing, 6).frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(searching ? 0.04 : 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(searching ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.06), lineWidth: searching ? 1.5 : 1))
            .animation(.easeOut(duration: 0.15), value: searching)
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) { chips }
                }
                Text("\(browser.count) \(browser.count == 1 ? "item" : "items")").font(.system(size: 11)).foregroundStyle(.tertiary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 20).padding(.top, 40).padding(.bottom, 14)
    }

    private var chips: some View {
        ForEach(Model.filters, id: \.tag) { f in
            FilterChip(title: f.title, on: browser.filter == f.tag) { browser.filter = f.tag }
        }
    }

    @ViewBuilder private var content: some View {
        if browser.clips.isEmpty {
            let empty = EmptyHistory(filter: browser.filter, query: browser.query)
            VStack(spacing: 10) {
                Image(systemName: empty.symbol)
                    .font(.system(size: 34, weight: .light)).foregroundStyle(.tertiary)
                    .frame(height: 40)
                Text(empty.title).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).padding(.horizontal, 32)
                if let hint = empty.hint { Text(hint).font(.system(size: 12)).foregroundStyle(.tertiary) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardMin, maximum: 260), spacing: Self.gap)], spacing: Self.gap) {
                        ForEach(browser.clips) { c in
                            HistoryCard(clip: c, selected: c.id == browser.selection, device: model.devices[c.origin])
                                .id(c.id)
                                // Through the browser, so the inspector's Copy button says whether it worked.
                                .onTapGesture(count: 2) {
                                    if c.remote { model.pick(c, false) } else { browser.selection = c.id; browser.copySelected() }
                                }
                                .simultaneousGesture(TapGesture().onEnded { browser.selection = c.id })
                                .onDrag { dragItem(c) }
                                .contextMenu {
                                    HistoryActions(clip: c, device: model.devices[c.origin], linked: model.linked,
                                                   model: model, browser: browser)
                                }
                                .onAppear { browser.loadMore(after: c.id) }
                        }
                    }
                    .padding(Self.inset)
                }
                // The arrow keys move by whole rows, so they need to know how many cards fit across.
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { browser.columns = Self.columns(for: g.size.width) }
                        .onChange(of: g.size.width) { _, w in browser.columns = Self.columns(for: w) }
                })
                // Keep a card picked with the keyboard in view, without jumping when it's already on screen.
                .onChange(of: browser.selection) { _, id in
                    guard let id else { return }
                    withAnimation(Motion.reduced ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo(id) }
                }
            }
        }
    }

    private static let cardMin: CGFloat = 170, gap: CGFloat = 14, inset: CGFloat = 20

    /// The same sum LazyVGrid does for adaptive columns: as many minimum-width cards as fit, gaps included.
    static func columns(for width: CGFloat) -> Int {
        max(1, Int((width - inset * 2 + gap) / (cardMin + gap)))
    }

    private func dragItem(_ c: Clip) -> NSItemProvider {
        if let p = c.imagePath ?? c.paths.first { return NSItemProvider(contentsOf: URL(fileURLWithPath: p)) ?? NSItemProvider() }
        return NSItemProvider(object: c.text as NSString)
    }
}

/// A History filter: solid accent when on, a quiet fill that brightens under the pointer when off.
struct FilterChip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(on ? Color.accentColor : Color.primary.opacity(hover ? 0.1 : 0.06)))
                .foregroundStyle(on ? Color.white : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.15), value: on)
        .onHover { hover = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct HistoryCard: View {
    let clip: Clip
    let selected: Bool
    let device: String?
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            preview
                .frame(height: 118).frame(maxWidth: .infinity)
                .clipped()
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
                Text([device, clip.source, ago(clip.created)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 30)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Surface.card))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor).opacity(hover ? 1 : 0.6), lineWidth: selected ? 2 : 1))
        .shadow(color: .black.opacity(hover ? 0.12 : 0.04), radius: hover ? 8 : 3, y: hover ? 3 : 1)
        .scaleEffect(hover && !reduceMotion ? 1.012 : 1)
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.15), value: selected)
        .onHover { hover = $0 }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Double-click to copy")
    }

    @ViewBuilder private var preview: some View {
        if let p = clip.imagePath {
            ZStack {
                Color.primary.opacity(0.04)
                Thumb(path: p, px: 520)
            }
        } else if let p = clip.paths.first {
            VStack(spacing: 6) {
                Image(nsImage: FileIcons.icon(p)).resizable().frame(width: 48, height: 48)
                Text(clip.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
                    .font(.system(size: 11.5, weight: .medium)).lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 10)
            }
        } else if let c = hexColor(clip.text) {
            // A pale swatch gets dark text, so #FFFFFF or a pastel never hides its own label.
            let light = (hexLuminance(clip.text) ?? 0) > 0.3
            ZStack(alignment: .bottomLeading) {
                c
                Text(clip.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(light ? Color.black.opacity(0.75) : Color.white)
                    .shadow(color: light ? .clear : .black.opacity(0.35), radius: 2)
                    .padding(10)
            }
        } else {
            Text(clip.text.prefix(600))
                .font(.system(size: 12, design: isURL(clip.text) ? .default : .monospaced))
                .foregroundStyle(isURL(clip.text) ? Color.accentColor : Color.primary)
                .lineLimit(6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        }
    }

    private var symbol: String {
        if clip.remote { return "icloud.and.arrow.down" }
        switch clip.source {
        case "Screenshot": return "camera.viewfinder"
        case "Downloads": return "arrow.down.circle"
        case "iPhone": return "iphone"
        default: return clip.kind == "image" ? "photo" : clip.kind == "file" ? "doc" : isURL(clip.text) ? "link" : "text.alignleft"
        }
    }
}

/// Copy, open, send and delete, the same for a card's menu and the inspector.
struct HistoryActions: View {
    let clip: Clip
    let device: String?
    let linked: [Hello]
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        if clip.remote {
            Button("Get from \(device ?? "other device")") { SyncEngine.shared.get(clip.hash) }
        } else {
            Button("Copy") { model.pick(clip, false) }
            if clip.polishPath != nil {
                Button("Polish") { model.polish(clip) }
                Button("Edit in Polish…") { model.editInPolish(clip) }
            }
            if let p = clip.imagePath ?? clip.paths.first {
                Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
            }
            if clip.kind != "text", !linked.isEmpty {
                Menu("Send to") {
                    ForEach(linked, id: \.device) { h in Button(h.name) { SyncEngine.shared.send(clip.hash, toDevice: h.device) } }
                }
            }
        }
        Divider()
        Button("Delete", role: .destructive) { browser.delete(clip) }
    }
}

struct HistoryInspector: View {
    let clip: Clip
    let device: String?
    let linked: [Hello]
    let copyFeedback: Bool?
    let polishStatus: OneShotStatus?
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer()
                Button { browser.selection = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(Circle())
                }
                .buttonStyle(HoverButtonStyle(shape: Circle())).foregroundStyle(.secondary)
                .help("Close  esc").accessibilityLabel("Close")
            }
            preview
                .frame(maxWidth: .infinity, maxHeight: 260)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 6) {
                fact("From", [device, clip.source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                fact("Copied", clip.created.formatted(date: .abbreviated, time: .shortened))
                if let s = size { fact("Size", s) }
                if let p = clip.imagePath ?? clip.paths.first { fact("Where", (p as NSString).abbreviatingWithTildeInPath) }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if clip.remote {
                    Button { SyncEngine.shared.get(clip.hash) } label: { Label("Get", systemImage: "arrow.down.circle").frame(maxWidth: .infinity) }
                        .controlSize(.large).buttonStyle(.borderedProminent)
                } else {
                    Button { browser.copySelected() } label: {
                        Label(copyFeedback.map { $0 ? "Copied" : "Couldn't copy" } ?? "Copy",
                              systemImage: copyFeedback.map { $0 ? "checkmark" : "exclamationmark.circle" } ?? "doc.on.doc").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large).buttonStyle(.borderedProminent)
                    if clip.polishPath != nil {
                        Button { model.polish(clip) } label: {
                            if polishStatus == .rendering { ProgressView().controlSize(.small).frame(width: 52) }
                            else {
                                Label(polishStatus == .copied ? "Copied" : polishStatus == .failed ? "Failed" : "Polish",
                                      systemImage: polishStatus?.symbol ?? "sparkles")
                            }
                        }
                        .controlSize(.large).keyboardShortcut("e", modifiers: .command)
                        .accessibilityLabel("Polish and copy")
                        .help("Polish and copy  ⌘E")
                    }
                }
                Menu {
                    HistoryActions(clip: clip, device: device, linked: linked, model: model, browser: browser)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .controlSize(.large)
            }
        }
        .padding(16).padding(.top, 24)
        .background(Color.primary.opacity(0.025))
    }

    @ViewBuilder private var preview: some View {
        if let p = clip.imagePath {
            Thumb(path: p, px: 900, fit: true).id(p).padding(8)
        } else if let p = clip.paths.first {
            VStack(spacing: 8) {
                Image(nsImage: FileIcons.icon(p)).resizable().frame(width: 64, height: 64)
                Text(clip.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: "\n"))
                    .font(.system(size: 12)).multilineTextAlignment(.center).textSelection(.enabled)
            }
            .padding(20)
        } else {
            ScrollView {
                Text(clip.text.prefix(50_000)).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
    }

    private var title: String {
        switch clip.kind {
        case "image": return "Image"
        case "file": return clip.source == "Screenshot" ? "Screenshot" : clip.paths.count > 1 ? "\(clip.paths.count) files" : "File"
        default: return isURL(clip.text) ? "Link" : "Text"
        }
    }

    private var size: String? {
        if let p = clip.imagePath, let s = Thumbs.size(of: p) { return "\(Int(s.width)) × \(Int(s.height))" }
        if clip.kind == "text" { return "\(clip.text.count) characters" }
        let bytes = clip.paths.compactMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size]) as? Int64 }.reduce(0, +)
        return bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : nil
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            Text(value).font(.system(size: 11.5)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }
}
