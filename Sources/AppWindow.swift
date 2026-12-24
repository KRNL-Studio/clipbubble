import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Pages

enum AppPage: String, CaseIterable, Identifiable {
    case history, general, capture, screenshots, devices, pro, appearance, agents, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .general: return "General"
        case .capture: return "Capture"
        case .screenshots: return "Screenshots"
        case .devices: return "Devices"
        case .appearance: return "Appearance"
        case .pro: return "ClipBubble Pro"
        case .agents: return "AI Agents"
        case .about: return "About"
        }
    }

    var blurb: String {
        switch self {
        case .history: return "Everything you copied in the last 7 days."
        case .general: return "Your floating tile, shortcuts and updates."
        case .capture: return "What ClipBubble saves, and the access it needs."
        case .screenshots: return "Every screenshot you take, ready to paste or share."
        case .devices: return "Your other computers and your iPhone, synced over your own network."
        case .appearance: return "Choose a theme and decide what the floating tile shows."
        case .pro: return "Manage your desktop license and linked devices."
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
        case .appearance: return "circle.lefthalf.filled"
        case .pro: return "key"
        case .agents: return "sparkles"
        case .about: return "info.circle.fill"
        }
    }

    /// The sidebar groups pages under these.
    static let groups: [(String?, [AppPage])] = [
        (nil, [.history]),
        ("Settings", [.general, .appearance, .capture, .screenshots, .devices, .pro]),
        ("Integrations", [.agents]),
        (nil, [.about]),
    ]
}

final class AppNav: ObservableObject {
    @Published var page: AppPage = .history
    let windowVisibility = CurrentValueSubject<Bool, Never>(false)
    var runSetup: () -> Void = {}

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
        // Pro on or off changes how far back every list reaches.
        ProStore.shared.onChange.append { [weak self] in
            guard let self else { return }
            self.model.reload()
            self.model.reloadRecent()
            self.history.reload()
        }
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
        let main = NSHostingController(rootView: AppRootView(model: model, nav: nav, history: history).environmentObject(nav))
        main.sizingOptions = []
        w.contentViewController = main
    }

    /// Pictures were read: a search that's on screen may find more now.
    func picturesRead() {
        if !history.query.isEmpty { historyChanged() }
    }

    /// History changed somewhere: the History page follows while it's on screen.
    func historyChanged() {
        guard isVisible, nav.page == .history else { return }
        history.reload()
    }

    func handleKey(_ e: NSEvent) -> NSEvent? {
        guard !onboarding.isRunning, e.window != nil, e.window === window, nav.page == .history else { return e }
        let modifiers = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == [.command, .shift], e.charactersIgnoringModifiers?.lowercased() == "x",
           let clip = history.selected, clip.polishPath != nil {
            model.redact(clip)
            return nil
        }
        if modifiers == [.command, .shift], e.charactersIgnoringModifiers?.lowercased() == "e",
           let clip = history.selected, clip.polishPath != nil {
            model.editInPolish(clip)
            return nil
        }
        if isUndo(e), history.undoDelete() { return nil }
        if modifiers == .command, e.charactersIgnoringModifiers?.lowercased() == "f" {
            history.focusSearch.send()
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
        w.titlebarSeparatorStyle = .none
        w.backgroundColor = NSColor(K.frame)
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
    let model: Model
    @ObservedObject var nav: AppNav
    let history: HistoryBrowser

    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(model: model, nav: nav)
                .frame(width: 202)
                .environment(\.colorScheme, look.frameScheme)
            Filling {
                switch nav.page {
                case .history: HistoryPage(model: model, browser: history)
                case .general: GeneralPage(model: model)
                case .capture: CapturePage(model: model)
                case .screenshots: ScreenshotsPage(model: model)
                case .devices: DevicesPage(model: model)
                case .appearance: AppearancePage(model: model)
                case .pro: ProPage()
                case .agents: AgentsPage()
                case .about: AboutPage()
                }
            }
            .id(nav.page)
            .foregroundStyle(look.text)
            .background(look.page)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .environment(\.colorScheme, look.scheme)
            .padding([.top, .bottom, .trailing], 12)
        }
        .font(.read(13))
        .tint(look.tint)
        .background(look.frame.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: nav.page) { _, p in if p == .history { history.reload() } }
        .onChange(of: model.prefsTick) { history.reload() }
    }
}

/// Takes the size it's offered without asking what's inside. SwiftUI otherwise passes every change of a word up through
/// all the stacks and frames around it, measuring each of them several times.
struct Filling: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

struct Sidebar: View {
    let model: Model
    @ObservedObject private var health = LinkHealth.shared
    @ObservedObject var nav: AppNav
    @ObservedObject private var updater = Updater.shared

    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed
    @State private var hovered: AppPage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                ClipMark(size: 31)
                Text("ClipBubble").font(.label(18)).tracking(-0.6).foregroundStyle(look.frameText)
            }
            .padding(.leading, 10).padding(.top, 39).padding(.bottom, 19)
            ForEach(Array(AppPage.groups.enumerated()), id: \.offset) { index, group in
                if index == AppPage.groups.count - 1 { Spacer(minLength: 4) }
                if let title = group.0 {
                    Text(title.uppercased()).font(.fact(10)).tracking(0.65).foregroundStyle(look.quiet)
                        .padding(.leading, 13).padding(.top, 17).padding(.bottom, 7)
                }
                ForEach(group.1) { page in entry(page) }
            }
            Rectangle().fill(look.divider).frame(height: 1).padding(.horizontal, 10).padding(.top, 9)
            status
        }
        .padding(.leading, 11)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("ClipBubble pages")
    }

    private func entry(_ page: AppPage) -> some View {
        let active = nav.page == page
        return Button { nav.page = page } label: {
            HStack(spacing: 10) {
                Image(systemName: page.symbol).font(.system(size: 13, weight: .medium)).frame(width: 19)
                    .foregroundStyle(active ? look.text : look.quiet)
                Text(page.title).font(active ? .label(14) : .read(14))
                Spacer(minLength: 3)
                if page == .devices, let issue = health.issues.first {
                    Circle().fill(K.attention).frame(width: 6, height: 6).accessibilityLabel(issue.title)
                } else if page == .general, updateAvailable {
                    Circle().fill(K.attention).frame(width: 6, height: 6).accessibilityLabel("Update available")
                }
            }
            .padding(.leading, 12).padding(.trailing, 15).frame(height: 36)
            .foregroundStyle(active ? look.text : look.frameText)
            .background {
                if active {
                    JoinedRow().fill(look.page).padding(.trailing, -0.5)
                } else if hovered == page {
                    RoundedRectangle(cornerRadius: 9).fill(look.hover).padding(.trailing, 9)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = page } else if hovered == page { hovered = nil }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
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
                Circle().fill(model.syncPaused ? look.quiet : live > 0 ? (look == .light ? K.moss : K.mint) : connecting ? K.attention : look.quiet)
                    .frame(width: 7, height: 7)
                Text(text).font(.read(12)).foregroundStyle(look.quiet).lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 13).padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - History

/// The History page's own search, filter and selection, so it never fights the panel over them.
@Observable
final class HistoryBrowser {
    private static let pageSize = 100
    let focusSearch = PassthroughSubject<Void, Never>()
    let model: Model
    /// Everything one reading of the history found. In one piece, because SwiftUI updates the page once for every
    /// property that changes, even when they change together.
    struct Results {
        var clips: [Clip] = []
        /// How many there are in all; `clips` has the first pages of them.
        var count = 0
        var matches = PictureMatches()
        /// Kept items older than the free tier shows, for the row that offers Pro.
        var locked = 0
        /// Ages count from here, so they're right again each time the page opens.
        var asOf = Date()
    }
    private(set) var results = Results()
    var clips: [Clip] { results.clips }
    var query = "" { didSet { if query != oldValue { reload(resetPages: true) } } }
    var filter = "all" { didSet { if filter != oldValue { reload(resetPages: true) } } }
    var selection: Int64? {
        didSet {
            guard selection != oldValue else { return }
            clearCopyFeedback()
            if inspecting != (selection != nil) { inspecting = selection != nil }
        }
    }
    /// Whether something is selected, for what doesn't care which.
    private(set) var inspecting = false
    private(set) var copyFeedback: Bool?
    @ObservationIgnored private var copyFeedbackReset: DispatchWorkItem?
    /// How many cards fit across the grid right now, so ↑ and ↓ move by a whole row. Set by the page as it lays out.
    @ObservationIgnored var columns = 1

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
        return clips.first { $0.id == selection } ?? page(limit: 1, id: selection)?.first
    }

    func reload(resetPages: Bool = false) {
        model.refreshDeviceNames()
        let limit = resetPages ? Self.pageSize : max(Self.pageSize, clips.count)
        guard let rows = page(limit: limit), let total = total(with: rows, limit: limit) else { return }
        let (kind, source) = Model.scope(filter)
        results = Results(clips: rows, count: total, matches: PictureMatches(query, in: rows, db: model.db),
                          locked: Tier.sinceHours.flatMap { model.db.count(kind: kind, source: source, query: query, olderThanHours: $0) } ?? 0)
        if selection != nil, selected == nil { selection = nil }
        Thumbs.prewarm(clips.prefix(60))
    }

    func loadMore(after id: Int64) {
        guard let last = clips.last, id == last.id, clips.count < results.count,
              let rows = page(limit: Self.pageSize, after: last), let total = total(with: clips + rows, limit: clips.count + Self.pageSize) else { return }
        var longer = results
        longer.count = total
        longer.clips += rows
        longer.matches.add(PictureMatches(query, in: rows, db: model.db))
        results = longer
    }

    private func page(limit: Int, after cursor: Clip? = nil, id: Int64? = nil) -> [Clip]? {
        let (kind, source) = Model.scope(filter)
        return model.db.page(kind: kind, source: source, query: query, sinceHours: Tier.sinceHours, after: cursor, id: id, limit: limit)
    }

    /// How many there are in all. Only worth counting when they didn't all fit.
    private func total(with rows: [Clip], limit: Int) -> Int? {
        guard rows.count >= limit else { return rows.count }
        let (kind, source) = Model.scope(filter)
        return model.db.count(kind: kind, source: source, query: query, sinceHours: Tier.sinceHours)
    }

    /// Returns whether the keyboard shortcut had a selected item to copy.
    @discardableResult
    func copySelected() -> Bool {
        guard let clip = selected, !clip.remote else { return false }
        clearCopyFeedback()
        model.pick(clip, false) { [weak self] feedback in
            guard let self, self.selection == clip.id else { return }
            self.copyFeedback = feedback
            self.copyFeedbackReset = .onMain(after: 1.2) { [weak self] in self?.clearCopyFeedback() }
        }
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
        if wasSelected { selection = nil }
        model.delete(c)
        // The window follows by itself while it's on screen.
        if clips.contains(where: { $0.id == c.id }) { reload() }
        if wasSelected, let index, !clips.isEmpty { selection = clips[min(index, clips.count - 1)].id }
    }

    /// Whether there was a deleted card to bring back. It comes back selected, so it's easy to see which one it was.
    @discardableResult
    func undoDelete() -> Bool {
        guard let clip = model.undoDelete() else { return false }
        if !clips.contains(where: { $0.id == clip.id }) { reload() }
        if clips.contains(where: { $0.id == clip.id }) { selection = clip.id }
        return true
    }
}

/// Each part reads only what it shows, so moving the selection redraws two items and the inspector, not every item.
struct HistoryPage: View {
    let model: Model
    let browser: HistoryBrowser
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed
    @AppStorage("history.grid") private var grid = false

    var body: some View {
        VStack(spacing: 0) {
            HistoryBar(browser: browser, look: look, grid: $grid)
            Rectangle().fill(look.line).frame(height: 1)
            GeometryReader { bounds in
                let width: CGFloat = bounds.size.width < 620 ? 251 : 274
                HStack(spacing: 0) {
                    HistoryList(model: model, browser: browser, look: look, grid: grid)
                        .frame(width: max(1, bounds.size.width - (browser.inspecting ? width + 1 : 0)))
                        .overlay(alignment: .bottom) { DeletedToast(model: model, look: look) { browser.undoDelete() } }
                    if browser.inspecting {
                        Rectangle().fill(look.line).frame(width: 1)
                        HistoryInspector(model: model, browser: browser)
                            .frame(width: width)
                            .transition(.opacity)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: browser.inspecting)
    }
}

private struct HistoryBar: View {
    @Bindable var browser: HistoryBrowser
    let look: ClipAppearance
    @Binding var grid: Bool
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 12) {
                Text("History").font(.label(29)).tracking(-1.1).fixedSize()
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(look.muted)
                    TextField("Search history", text: $browser.query)
                        .textFieldStyle(.plain).font(.read(13)).focused($searching)
                    if browser.query.isEmpty {
                        ShortcutKey(text: "⌘F").foregroundStyle(look.muted)
                    } else {
                        Button { browser.query = ""; searching = true } label: {
                            Image(systemName: "xmark").frame(width: 22, height: 26).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("Clear search").help("Clear search  esc")
                    }
                }
                .padding(.leading, 11).padding(.trailing, 8).frame(maxWidth: 268, minHeight: 34)
                .background(look.text.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? look.text.opacity(0.5) : look.line))
                HStack(spacing: 2) {
                    layoutButton("list.bullet", "List", false)
                    layoutButton("square.grid.2x2", "Grid", true)
                }.padding(3).background(look.text.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 19) {
                        ForEach(Model.filters, id: \.tag) { f in
                            let active = f.tag == browser.filter
                            Button { browser.filter = f.tag } label: {
                                Text(f.title).font(.label(12.5)).fixedSize()
                                    .foregroundStyle(active ? look.text : look.muted)
                                    .frame(height: 39)
                                    .overlay(alignment: .bottom) {
                                        if active { Rectangle().fill(look.text).frame(height: 2) }
                                    }
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                }.fixedSize(horizontal: false, vertical: true)
                Text("\(browser.results.count) " + (browser.results.count == 1 ? "ITEM" : "ITEMS"))
                    .font(.fact(11)).tracking(0.4).foregroundStyle(look.muted).fixedSize()
            }
        }
        .padding(.horizontal, 22).padding(.top, 18)
        .onAppear { searching = true }
        .onReceive(browser.focusSearch) { searching = true }
    }

    private func layoutButton(_ symbol: String, _ name: String, _ usesGrid: Bool) -> some View {
        let active = usesGrid == grid
        return Button { grid = usesGrid } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 32, height: 28).foregroundStyle(active ? look.selectedText : look.muted)
                .background(active ? look.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(name).accessibilityLabel(name)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct HistoryList: View {
    let model: Model
    let browser: HistoryBrowser
    let look: ClipAppearance
    let grid: Bool

    var body: some View {
        let results = browser.results
        if results.clips.isEmpty { empty } else {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if grid {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardMin), spacing: Self.gap)], spacing: Self.gap) { items(results) }
                                .padding(Self.inset)
                        } else {
                            LazyVStack(spacing: 0) { items(results) }.padding(10)
                        }
                    }
                    .background { HistoryFollow(browser: browser, proxy: proxy) }
                    // After the last page, so it never sits between items.
                    if results.locked > 0, results.clips.count >= results.count {
                        LockedHistoryRow(count: results.locked).padding(.horizontal, 20).padding(.bottom, 20)
                    }
                }
                // The arrow keys move by whole rows, so they need to know how many cards fit across.
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { browser.columns = grid ? Self.columns(for: g.size.width) : 1 }
                        .onChange(of: grid) { _, enabled in browser.columns = enabled ? Self.columns(for: g.size.width) : 1 }
                        .onChange(of: g.size.width) { _, w in browser.columns = grid ? Self.columns(for: w) : 1 }
                })
            }
        }
    }

    private func items(_ results: HistoryBrowser.Results) -> some View {
        ForEach(results.clips) { c in
            HistoryItem(clip: c, device: model.devices[c.origin], age: ago(c.created, asOf: results.asOf), match: results.matches[c.hash],
                        look: look, grid: grid, model: model, browser: browser)
        }
    }

    private var empty: some View {
        let empty = EmptyHistory(filter: browser.filter, query: browser.query)
        return VStack(spacing: 10) {
            Image(systemName: empty.symbol)
                .font(.system(size: 30, weight: .regular)).foregroundStyle(look.muted)
                .frame(height: 40)
            Text(empty.title).font(.label(17))
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 32)
            if let hint = empty.hint { Text(hint).font(.read(13)).foregroundStyle(look.muted) }
            if browser.results.locked > 0 { LockedHistoryRow(count: browser.results.locked).frame(maxWidth: 460).padding(.top, 10) }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private static let cardMin: CGFloat = 170, gap: CGFloat = 12, inset: CGFloat = 18

    /// The same sum LazyVGrid does for adaptive columns: as many minimum-width cards as fit, gaps included.
    static func columns(for width: CGFloat) -> Int {
        max(1, Int((width - inset * 2 + gap) / (cardMin + gap)))
    }
}

/// Keeps an item picked with the keyboard in view, without jumping when it's already on screen.
private struct HistoryFollow: View {
    let browser: HistoryBrowser
    let proxy: ScrollViewProxy

    var body: some View {
        Color.clear.onChange(of: browser.selection) { _, id in
            guard let id else { return }
            withAnimation(Motion.reduced ? nil : .easeOut(duration: 0.18)) { proxy.scrollTo(id) }
        }
    }
}

/// One item, as a line or a card, and what clicking and dragging it do.
private struct HistoryItem: View {
    let clip: Clip
    let device: String?
    let age: String
    let match: PictureMatch?
    let look: ClipAppearance
    let grid: Bool
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        let selected = clip.id == browser.selection
        Group {
            if grid {
                HistoryCard(clip: clip, selected: selected, device: device, age: age, look: look, match: match)
            } else {
                HistoryLine(clip: clip, selected: selected, device: device, age: age, look: look, inspecting: browser.inspecting,
                            match: match, model: model)
            }
        }
        // Through the browser, so the inspector's Copy button says whether it worked.
        .onTapGesture(count: 2) {
            if clip.remote { model.pick(clip, false) } else { browser.selection = clip.id; browser.copySelected() }
        }
        .simultaneousGesture(TapGesture().onEnded { browser.selection = clip.id })
        .attachmentDrag(clip, model: model)
        .contextMenu { HistoryActions(clip: clip, model: model, browser: browser) }
        .onAppear { browser.loadMore(after: clip.id) }
    }
}

private struct HistoryLine: View {
    let clip: Clip
    let selected: Bool
    let device: String?
    let age: String
    let look: ClipAppearance
    let inspecting: Bool
    let match: PictureMatch?
    let model: Model
    @State private var hover = false

    /// Wide enough for "Rohit’s MacBook · Safari" to say what matters before it's cut.
    static let sourceWidth: CGFloat = 148
    private var secondary: Color { selected ? look.hoverText : look.muted }

    @ViewBuilder private var title: some View {
        if let match { match.label(look: secondary) }
        else {
            Text(clip.clipboardTitle).font(.read(13.5)).lineLimit(1)
                .truncationMode(clip.kind == "file" ? .middle : .tail)
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            Tile(clip: clip, side: 24)
            title.frame(maxWidth: .infinity, alignment: .leading)
            // The inspector says where it came from, and leaves less room for it here.
            if !inspecting {
                Group {
                    if hover, clip.polishPath != nil {
                        HStack(spacing: 4) {
                            action("Redact", "eye.slash", "⇧⌘X") { model.redact(clip) }
                            action("Polish and copy", "sparkles", "⌘E") { model.polish(clip) }
                        }
                    } else {
                        Text([device, clip.source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.read(12.5)).lineLimit(1).truncationMode(.tail).foregroundStyle(secondary)
                    }
                }
                .frame(width: Self.sourceWidth, alignment: .leading)
            }
            Group {
                if clip.remote {
                    Image(systemName: "icloud.and.arrow.down").font(.system(size: 12, weight: .medium))
                        .help("Still on \(device ?? "the other device")").accessibilityLabel("Waiting for download")
                } else {
                    Text(age).font(.fact(11.5)).lineLimit(1).fixedSize()
                }
            }
            .foregroundStyle(secondary).frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 12).frame(height: Self.height)
        .foregroundStyle(selected ? look.selectedText : look.text)
        .background(selected ? look.selection : look.text.opacity(hover ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle()).onHover { hover = $0 }.warmsDrag(clip, hover)
        .environment(\.colorScheme, selected ? look.selectedScheme : look.scheme)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Double-click to copy")
    }

    static let height: CGFloat = 36

    private func action(_ name: String, _ symbol: String, _ keys: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).frame(width: 28, height: 26)
        }
        .buttonStyle(HoverButtonStyle(shape: RoundedRectangle(cornerRadius: 6, style: .continuous), rest: 0.08))
        .accessibilityLabel(name).help(name + "  " + keys)
    }
}

extension PictureMatch {
    /// The words around a match, with the match itself standing out.
    func label(look secondary: Color, size: CGFloat = 13.5) -> some View {
        // Joined with +: `Text("\(a)\(b)")` also looks for a translation, on every redraw.
        (Text(verbatim: before) + Text(verbatim: hit).font(.label(size)).foregroundColor(.primary) + Text(verbatim: after))
            .font(.read(size)).foregroundColor(secondary).lineLimit(1).truncationMode(.tail)
    }
}

struct HistoryCard: View {
    let clip: Clip
    let selected: Bool
    let device: String?
    let age: String
    let look: ClipAppearance
    let match: PictureMatch?
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            preview
                .frame(height: 118).frame(maxWidth: .infinity)
                .clipped()
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(.secondary)
                if let match {
                    match.label(look: .secondary, size: 12)
                } else {
                    Text([device, clip.source, age].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.read(12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 32)
            .overlay(alignment: .top) { Rectangle().fill(look.line).frame(height: 0.5) }
        }
        .background(look == .dark ? K.charcoal : K.white)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(selected ? look.text : (hover ? look.muted : look.line), lineWidth: selected ? 2 : 1))
        .animation(.easeOut(duration: 0.12), value: hover)
        .animation(.easeOut(duration: 0.15), value: selected)
        .onHover { hover = $0 }.warmsDrag(clip, hover)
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
                    .font(.read(12)).lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 10)
            }
        } else if let c = hexColor(clip.text) {
            // A pale swatch gets dark text, so #FFFFFF or a pastel never hides its own label.
            let light = (hexLuminance(clip.text) ?? 0) > 0.3
            ZStack(alignment: .bottomLeading) {
                c
                Text(clip.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.fact(12))
                    .foregroundStyle(light ? Color.black.opacity(0.75) : Color.white)
                    .shadow(color: light ? .clear : .black.opacity(0.35), radius: 2)
                    .padding(10)
            }
        } else {
            Text(clip.text.prefix(600))
                .font(.read(13))
                .foregroundStyle(isURL(clip.text) ? look.tint : look.text)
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
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        if clip.remote {
            Button("Get from \(model.devices[clip.origin] ?? "other device")") { SyncEngine.shared.get(clip.hash) }
        } else {
            Button("Copy") { model.pick(clip, false) }
            if clip.singleImage != nil {
                Button("Copy as File") { model.pick(clip, false, asFile: true) }
            }
            if clip.polishPath != nil {
                Button("Redact…") { model.redact(clip) }
                Button("Polish") { model.polish(clip) }
                Button("Edit in Polish…") { model.editInPolish(clip) }
            }
            if clip.imagePath != nil { Button("Copy Text") { model.copyText(in: clip) } }
            if let p = clip.imagePath ?? clip.paths.first {
                Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
            }
            if clip.kind != "text", !model.linked.isEmpty {
                Menu("Send to") {
                    ForEach(model.linked, id: \.device) { h in Button(h.name) { SyncEngine.shared.send(clip.hash, toDevice: h.device) } }
                }
            }
        }
        Divider()
        Button("Delete", role: .destructive) { browser.delete(clip) }
    }
}

/// The selected item, large, with everything known about it.
struct HistoryInspector: View {
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        if let clip = browser.selected { InspectedClip(clip: clip, model: model, browser: browser) }
    }
}

private struct InspectedClip: View {
    let clip: Clip
    let model: Model
    let browser: HistoryBrowser

    var body: some View {
        let copyFeedback = browser.copyFeedback, polishStatus = model.polishStatus(for: clip)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.label(17)).lineLimit(1)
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
                fact("From", [model.devices[clip.origin], clip.source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                fact("Copied", clip.created.formatted(date: .abbreviated, time: .shortened))
                if let s = size { fact("Size", s) }
                if let p = clip.imagePath ?? clip.paths.first { fact("Where", (p as NSString).abbreviatingWithTildeInPath) }
            }
            Spacer(minLength: 0)
            if clip.polishPath != nil {
                Button { model.redact(clip) } label: {
                    HStack {
                        Label("Redact", systemImage: "eye.slash")
                        Spacer()
                        ShortcutKey(text: "⇧⌘X")
                    }
                }
                .buttonStyle(ClipButton()).help("Choose what to cover before sharing")
            }
            HStack(spacing: 8) {
                if clip.remote {
                    Button { SyncEngine.shared.get(clip.hash) } label: { Label("Get", systemImage: "arrow.down.circle").frame(maxWidth: .infinity) }
                        .controlSize(.large).buttonStyle(ClipButton(primary: true))
                } else {
                    Button { browser.copySelected() } label: {
                        Label(copyFeedback.map { $0 ? "Copied" : "Couldn't copy" } ?? "Copy",
                              systemImage: copyFeedback.map { $0 ? "checkmark" : "exclamationmark.circle" } ?? "doc.on.doc").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large).buttonStyle(ClipButton(primary: true))
                    if clip.polishPath != nil {
                        Button { model.polish(clip) } label: {
                            if polishStatus == .rendering { ProgressView().controlSize(.small).frame(width: 52) }
                            else {
                                Label(polishStatus == .copied ? "Copied" : polishStatus == .failed ? "Failed" : "Polish",
                                      systemImage: polishStatus?.symbol ?? "sparkles")
                            }
                        }
                        .controlSize(.large).buttonStyle(ClipButton()).keyboardShortcut("e", modifiers: .command)
                        .accessibilityLabel("Polish and copy")
                        .help("Polish and copy  ⌘E")
                    }
                }
                Menu {
                    HistoryActions(clip: clip, model: model, browser: browser)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(14)
        .background(Color.primary.opacity(0.025))
    }

    @ViewBuilder private var preview: some View {
        if let p = clip.imagePath {
            Thumb(path: p, px: 900, fit: true).id(p).padding(8)
        } else if let p = clip.paths.first {
            VStack(spacing: 8) {
                Image(nsImage: FileIcons.icon(p)).resizable().frame(width: 64, height: 64)
                Text(clip.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: "\n"))
                    .font(.read(12)).multilineTextAlignment(.center).textSelection(.enabled)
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
            Text(label).font(.read(12)).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            Text(value).font(.read(12)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }
}
