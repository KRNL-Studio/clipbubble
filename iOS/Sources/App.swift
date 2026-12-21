import AVFoundation
import Combine
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

@main
struct ClipBubbleApp: App {
    @StateObject private var model = Model()
    @AppStorage("appearance") private var appearance = Appearance.mixed
    @Environment(\.scenePhase) private var phase

    init() { Brand.styleBars() }

    var body: some Scene {
        WindowGroup {
            HistoryView().environmentObject(model)
                .tint(Brand.tint)
                .fullScreenCover(item: $model.polishing) { image in
                    PolishEditor(url: image.url, preferences: PolishPreferences(defaults: Platform.defaults),
                                 redactOnOpen: image.redact, saveToHistory: { await model.savePolishedImage($0, for: image) })
                        .tint(Brand.tint)
                }
                .onOpenURL { model.open($0) }
                // Set on the window, not with preferredColorScheme, which leaves sheets behind and doesn't switch back to System.
                .onChange(of: appearance, initial: true) {
                    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                        scene.windows.forEach { $0.overrideUserInterfaceStyle = appearance.style }
                    }
                }
                // While the app is open it holds the link, and the keyboard leaves it alone (see SyncEngine.suspend).
                .onChange(of: phase, initial: true) {
                    guard phase != .inactive else { return }
                    model.setForeground(phase == .active)
                    model.heartbeat(phase == .active)
                    if !Platform.syncDisabled { SyncEngine.shared.suspend(phase == .background) }
                    if phase == .active { model.refreshSharedHistory() }
                }
        }
    }
}

enum Appearance: String, CaseIterable {
    case mixed = "Mixed", system = "System", light = "Light", dark = "Dark"

    var style: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .mixed, .light: return .light
        case .dark: return .dark
        }
    }
}

/// An alert in a window of its own. One in the app's window stays hidden behind an open sheet, or is lost while a sheet
/// opens, and a pairing link can arrive at any moment, even as the app launches.
@MainActor
enum Prompt {
    private static var window: UIWindow?
    private static var pendingAnswer: ((Bool) -> Void)?

    static func show(_ title: String, _ message: String, ok: String = "OK", cancel: String? = nil, answer: @escaping (Bool) -> Void = { _ in }) {
        finish(false)
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return answer(false) }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.overrideUserInterfaceStyle = scene.windows.first?.overrideUserInterfaceStyle ?? .unspecified
        w.rootViewController = UIViewController()
        w.isHidden = false
        window = w
        pendingAnswer = answer
        func button(_ title: String, _ style: UIAlertAction.Style, _ yes: Bool) -> UIAlertAction {
            UIAlertAction(title: title, style: style) { [weak w] _ in
                guard let w, window === w else { return }
                finish(yes)
            }
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let cancel { alert.addAction(button(cancel, .cancel, false)) }
        alert.addAction(button(ok, .default, true))
        w.rootViewController?.present(alert, animated: true)
    }

    private static func finish(_ yes: Bool) {
        let answer = pendingAnswer
        pendingAnswer = nil
        window?.isHidden = true
        window = nil
        answer?(yes)
    }
}

/// The short line at the bottom of every tab.
struct Line: Equatable {
    enum Look { case done, failed, busy }
    var text: String
    var look = Look.done
}

/// History and link state for the screens. Everything here is read and changed on the main thread.
@MainActor
final class Model: ObservableObject {
    @Published var clips: [Clip] = []
    @Published private(set) var revision = 0
    @Published var hosts: [String] = SyncEngine.enabledHosts
    @Published var statuses: [String: LinkState] = [:]
    /// Computers that won't sync until you do something, for the banner in Recent.
    @Published private(set) var troubles: [LinkTrouble] = []
    @Published var devices: [String: String] = [:]
    @Published var query = "" { didSet { if oldValue != query { search() } } }
    private var pendingSearch: Task<Void, Never>?
    @Published private(set) var transfers: [String: Transfer] = [:]
    @Published private var toast: Line?
    @Published var showingLinkSheet = false { didSet { updateDiscovery() } }
    @Published var polishing: PolishImage?
    @Published var quickPolishing = false
    @Published private(set) var nearby: [DiscoveredPeer] = []
    @Published private(set) var verification: Verification?
    @Published private var pairingTask: Task<Void, Never>?
    var linking: Bool { pairingTask != nil }

    struct Verification {
        let name: String
        var code: String?
    }

    private enum PairedComputer {
        /// With every address its code gave, and the old links it takes the place of.
        case direct(DirectPeer, addresses: [String] = [], replacing: [String] = [])
        case ssh(alias: String, name: String)
    }

    private var confirmingLink = false
    /// The computer just linked, until it syncs or doesn't.
    @Published private var confirming: String?
    private var inForeground = false
    private var browser: DirectBrowser?
    private var demo = false
    private let db = DB()
    private var toastTask: Task<Void, Never>?
    private var shareObserver: NSObjectProtocol?

    init() {
        #if DEBUG
        #if targetEnvironment(simulator)
        if Platform.reviewFixtures { PreviewClips.add(to: db) }
        #endif
        // `-demo YES` (debug builds only): a linked Mac, Windows PC and Linux computer, and more nearby, without any
        // computers, for App Store screenshots.
        if UserDefaults.standard.bool(forKey: "demo") {
            let linked = [("you@macbook-pro.local", "MacBook Pro", "macos"), ("you@studio-pc", "Studio PC", "windows"),
                          ("you@dev-workstation", "Dev Workstation", "linux")]
            hosts = linked.map(\.0)
            statuses = Dictionary(uniqueKeysWithValues: linked.map { alias, name, os in
                (alias, LinkState.live(Hello(proto: 1, device: "demo-\(os)", name: name, os: os, version: "2.0.0", clock: 0)))
            })
            nearby = [DiscoveredPeer(demo: "Gaming PC", os: "windows"), DiscoveredPeer(demo: "MacBook Air", os: "macos"),
                      DiscoveredPeer(demo: "Home Server", os: "linux")]
            demo = true
            reload()
            return
        }
        #endif
        if Platform.syncDisabled {
            reload()
            return
        }
        let engine = SyncEngine.shared
        engine.onReceived = { [weak self] in self?.reloadSoon() }
        engine.onStatus = { [weak self] in
            guard let self, statuses != engine.statuses else { return }
            let newDevice = engine.statuses.contains { alias, state in state.ok && self.statuses[alias]?.ok != true }
            statuses = engine.statuses
            findTrouble()
            if newDevice { reloadSoon() }
        }
        engine.onApplied = { [weak self] _, peer in self?.say("On \(peer)'s clipboard") }
        engine.onTransfers = { [weak self] in self?.transfers = $0 }
        engine.start()
        reload()
        prune()
        shareObserver = NotificationCenter.default.addObserver(forName: ShareOutbox.saved, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshSharedHistory() }
        }
        ShareOutbox.forwardWakeups()
        // The share sheet and the keyboard write to the same history while the app is away.
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.prune()
                self?.hosts = SyncEngine.enabledHosts
                self?.refreshSharedHistory()
            }
        }
    }

    deinit {
        if let shareObserver { NotificationCenter.default.removeObserver(shareObserver) }
    }

    /// Expiring week-old items sweeps the image folder, so it runs off the main thread, at launch and on each return.
    private func prune() {
        Task { [weak self] in
            await Task.detached(priority: .utility) { DB().prune() }.value
            self?.reloadSoon()
        }
    }

    func refreshSharedHistory() {
        // Coming back calls this twice (the scene and the app both wake); one read covers both.
        reloadSoon()
        guard !Platform.syncDisabled else { return }
        ShareSync.refresh()
        DispatchQueue.global(qos: .utility).async { ShareOutbox.recover() }
    }

    func setForeground(_ active: Bool) {
        inForeground = active
        updateDiscovery()
    }

    private func updateDiscovery() {
        if inForeground && !demo && !Platform.syncDisabled && (showingLinkSheet || !DirectPeers.all.isEmpty) {
            if browser == nil { browser = Pairing.browseNearby { [weak self] in self?.nearby = $0 } }
        } else {
            browser?.stop()
            browser = nil
        }
    }

    /// While the app is open it stamps the time every few seconds. The keyboard trusts a recent stamp, so an app that
    /// crashed while open doesn't leave it waiting for a link nobody holds.
    private var beat: Timer?
    func heartbeat(_ on: Bool) {
        beat?.invalidate()
        Platform.defaults.set(on ? Date().timeIntervalSince1970 : 0, forKey: "app.alive")
        connectingSince = [:]
        guard on else { return }
        beat = .scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Platform.defaults.set(Date().timeIntervalSince1970, forKey: "app.alive")
            Task { @MainActor in self?.findTrouble() }
        }
    }

    /// A link coming up delivers a burst of items and status changes; they share one read of the history instead of
    /// one each, which kept the main thread busy right as the screen should be scrolling.
    private var reloadQueued = false
    func reloadSoon() {
        guard !reloadQueued else { return }
        reloadQueued = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.reloadQueued else { return }
            self.reload()
        }
    }

    /// Typing should never do a full-text SQLite scan on the animation thread.
    /// A stale query must not replace fresh results after a copy, deletion or tab change.
    private func search() {
        pendingSearch?.cancel()
        let text = query
        pendingSearch = Task { [weak self] in
            if !text.isEmpty {
                do { try await Task.sleep(nanoseconds: 110_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) {
                DB().clips(query: text.isEmpty ? nil : text, preview: true)
            }.value
            guard !Task.isCancelled, let self, query == text else { return }
            clips = result
        }
    }

    func reload() {
        reloadQueued = false
        pendingSearch?.cancel()
        if query.isEmpty { clips = db.clips(preview: true) } else { search() }
        devices = db.deviceNames()
        revision += 1
    }

    /// The operating system of the device an item came from: "ios" for this iPhone, nil when unknown.
    func os(of origin: String) -> String? {
        guard !origin.isEmpty else { return "ios" }
        for case .live(let h) in statuses.values where h.device == origin || h.name == devices[origin] { return h.os }
        return DirectPeers.peer(id: origin)?.os
    }

    func clip(_ hash: String) -> Clip? { db.clip(hash: hash) }
    func whole(_ c: Clip) -> Clip { db.whole(c) }

    func add(_ alias: String) {
        let valid: Bool
        if DirectPeers.isDirect(alias) {
            valid = DirectPeers.deviceId(from: alias).flatMap { DirectPeers.peer(id: $0) } != nil
        } else {
            valid = SSHTarget(alias) != nil
        }
        guard valid else { return }
        if !hosts.contains(alias) { hosts.append(alias) }
        if statuses[alias]?.ok != true { statuses[alias] = .connecting }
        connectingSince[alias] = Date().timeIntervalSince1970
        SyncEngine.shared.enableOrRetry(alias)
    }

    func remove(_ alias: String) {
        hosts.removeAll { $0 == alias }
        statuses.removeValue(forKey: alias)
        connectingSince.removeValue(forKey: alias)
        if confirming == alias {
            confirmationTask?.cancel()
            confirming = nil
        }
        defer { findTrouble() }
        if let id = DirectPeers.deviceId(from: alias) {
            Pairing.unlinkDirect(id: id)
            updateDiscovery()
            return
        }
        SyncEngine.shared.setHost(alias, on: false)
        Addresses.forget(alias)
        // Left behind, the old host key would refuse this computer if it came back after a reinstall.
        guard let t = SSHTarget(alias), !hosts.contains(where: { SSHTarget($0)?.host == t.host && SSHTarget($0)?.port == t.port }) else { return }
        Platform.defaults.removeObject(forKey: t.hostKeyPreference)
    }

    func requestLink() { showingLinkSheet = true }
    func relink() { showingLinkSheet = true }

    private var connectingSince: [String: Double] = [:]
    private func findTrouble() {
        let now = Date().timeIntervalSince1970
        let found: [LinkTrouble] = hosts.compactMap { alias in
            guard alias != confirming else { return nil }
            var state = statuses[alias] ?? .connecting
            if state == .connecting {
                // Keep the warning while its link tries again, rather than blinking it away and back.
                if let shown = troubles.first(where: { $0.alias == alias }) { return shown }
                // A computer that's gone can take half a minute to time out. This long without an answer says it already.
                let since = connectingSince[alias] ?? now
                connectingSince[alias] = since
                guard now - since >= 8 else { return nil }
                state = .offline(Date())
            } else {
                connectingSince[alias] = nil
            }
            return LinkTrouble.find(alias: alias, name: HostRow(alias: alias, state: state).name, state: state,
                                    lastLive: Platform.defaults.double(forKey: "sync.lastLive." + alias), now: now)
        }
        if found != troubles { withAnimation(.snappy) { troubles = found } }
    }

    func redialAll() { hosts.forEach { SyncEngine.shared.redial($0) } }

    func delete(_ c: Clip) {
        db.delete(hash: c.hash)
        reload()
    }

    func clearHistory() {
        db.deleteAll()
        reload()
        say("History cleared")
    }

    func get(_ c: Clip) {
        let device = devices[c.origin] ?? "Your computer"
        SyncEngine.shared.get(c.hash) { [weak self] started in
            self?.say(started ? "Getting it from \(device)…" : "\(device) isn't connected", started ? .busy : .failed)
        }
    }

    func copy(_ c: Clip) {
        if c.remote { return get(c) }
        guard Clipboard.write(whole(c)) else { return say("Couldn't copy that", .failed) }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        say("Copied")
    }

    /// Paste: what's on this iPhone's clipboard joins the history and goes to every linked computer.
    func paste(_ providers: [NSItemProvider]) {
        Task {
            let added = await Inbox.add(providers, source: "Clipboard")
            reload()
            if added.isEmpty { return say("Nothing to paste", .failed) }
            say(hosts.isEmpty ? "Saved" : statuses.values.contains { $0.ok } ? "Sending…" : "Saved, sends when linked")
        }
    }

    func addText(_ t: String) -> Bool {
        guard let hash = Inbox.text(t, source: "iPhone") else { return false }
        added([hash])
        return true
    }

    func addFiles(_ urls: [URL]) {
        say("Adding…", .busy)
        Task { added(await Task.detached { urls.compactMap { Inbox.file($0, source: "iPhone") } }.value) }
    }

    /// Pictures join as images, so they paste as pictures on the computer; videos join as files.
    func addPhotos(_ items: [PhotosPickerItem]) {
        say("Adding…", .busy)
        Task {
            var hashes: [String] = []
            for item in items {
                guard let f = try? await item.loadTransferable(type: PickedFile.self) else { continue }
                let isImage = item.supportedContentTypes.contains { $0.conforms(to: .image) }
                let h = await Task.detached {
                    if !isImage { return Inbox.moved(f.url, source: "iPhone") }
                    defer { try? FileManager.default.removeItem(at: f.url.deletingLastPathComponent()) }
                    return Inbox.image(f.url, source: "iPhone")
                }.value
                if let h { hashes.append(h) }
            }
            added(hashes)
        }
    }

    /// Something added by hand is meant for the computers now, so files go over without waiting for Get.
    private func added(_ hashes: [String]) {
        reload()
        guard !hashes.isEmpty else { return say("Couldn't add that", .failed) }
        let engine = SyncEngine.shared
        for h in hashes where h.hasPrefix("f:") { engine.linked.forEach { engine.send(h, toDevice: $0.device) } }
        say(hosts.isEmpty ? "Added" : statuses.values.contains { $0.ok } ? "Sent to your computers" : "Added, sends when linked")
    }

    /// A pairing link from the Camera, a scan or anywhere else. Nothing leaves this iPhone until you say yes, because
    /// the computer you link gets everything you copy. Its address leads, since it can call itself anything.
    func open(_ url: URL) {
        guard let route = Pairing.QRRoute(url), !linking, !confirmingLink else { return }
        switch route {
        case .direct:
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            func item(_ name: String) -> String? { items?.first { $0.name == name }?.value }
            let addresses = item("h")?.split(separator: ",").map(String.init) ?? []
            guard let address = addresses.first else {
                return Prompt.show("Link a computer", Pairing.Failure.badLink.localizedDescription)
            }
            let (id, name) = (item("id") ?? "", item("n"))
            let old = Pairing.sshLinks(to: id, addresses: addresses, name: name ?? "", in: hosts, statuses: statuses)
            confirmQR(address: address, name: name) { [weak self] in
                self?.pairDirectQR(url, name: name, addresses: addresses, replacing: old)
            }
        case .ssh:
            guard let link = Pairing.Link(url) else {
                return Prompt.show("Link a computer", Pairing.Failure.badLink.localizedDescription)
            }
            confirmQR(address: link.hosts[0], name: link.name) { [weak self] in
                self?.beginPairing(with: link.name) {
                    let (alias, name) = try await Pairing.pair(link)
                    return .ssh(alias: alias, name: name)
                }
            }
        }
    }

    private func confirmQR(address: String, name: String?, onConfirm: @escaping () -> Void) {
        confirmingLink = true
        let claimedName = name.map { "The code says this computer is named \($0). " } ?? ""
        Prompt.show("Link the computer at \(address)?",
                    claimedName + "Linking syncs new copies and the last 7 days of ClipBubble history between this iPhone and the computer, when both are on the same Wi-Fi. Only link a computer you're setting up right now.",
                    ok: "Link", cancel: "Cancel") { [weak self] yes in
            self?.confirmingLink = false
            if yes { onConfirm() }
        }
    }

    func pairNearby(_ computer: DiscoveredPeer) {
        guard !linking, !confirmingLink else { return }
        let old = Pairing.sshLinks(to: computer.id, addresses: [], name: computer.name, in: hosts, statuses: statuses)
        beginPairing(with: computer.name) { [weak self] in
            self?.verification = Verification(name: computer.name)
            let engine = SyncEngine.shared
            let peer = try await DirectPairingClient.pairNearby(
                endpoint: computer.endpoint, expectedFPPrefix: computer.fingerprintPrefix,
                localIdentity: DirectIdentity.shared(deviceId: engine.device),
                deviceId: engine.device, name: engine.name, os: Platform.os
            ) { code in
                guard let self, self.pairingTask?.isCancelled == false else { return }
                self.verification?.code = code
            }
            guard peer.id == computer.id else { throw DirectPairError.invalidDevice }
            return .direct(peer, replacing: old)
        }
    }

    private func pairDirectQR(_ url: URL, name: String?, addresses: [String], replacing: [String]) {
        beginPairing(with: name) {
            let engine = SyncEngine.shared
            let peer = try await DirectPairingClient.pairQR(
                url: url, localIdentity: DirectIdentity.shared(deviceId: engine.device),
                deviceId: engine.device, name: engine.name, os: Platform.os
            )
            return .direct(peer, addresses: addresses, replacing: replacing)
        }
    }

    func cancelPairing() { pairingTask?.cancel() }

    /// `pair` can run more than once: not reaching the computer doesn't use up its code, so Try Again needs no new one.
    private func beginPairing(with name: String?, _ pair: @escaping @MainActor () async throws -> PairedComputer) {
        guard !linking else { return }
        pairingTask = Task { [self] in
            defer {
                pairingTask = nil
                verification = nil
            }
            do {
                let computer = try await pair()
                try Task.checkCancellation()
                let alias: String
                switch computer {
                case .direct(let peer, let addresses, let replacing):
                    DirectPeers.save(peer)
                    alias = DirectPeers.alias(for: peer.id)
                    let old = Pairing.sshLinks(to: peer.id, addresses: addresses + peer.addresses, name: peer.name, in: hosts, statuses: statuses)
                    Set(old + replacing).forEach(remove)
                    add(alias)
                case .ssh(let host, let name):
                    alias = host
                    HostRow.remember(name, for: alias)
                    add(alias)
                    Pairing.olderLinks(than: alias).forEach(remove)
                }
                showingLinkSheet = false
                confirm(alias)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case DirectPairError.unreachable, Pairing.Failure.unreachable:
                    Prompt.show("Your iPhone can't reach \(name ?? "the computer")",
                                "Check that both are on the same Wi\u{2011}Fi, then try again. If they already are, turn on Local Network for ClipBubble in the Settings app.",
                                ok: "Try Again", cancel: "Cancel") { [weak self] again in
                        if again { self?.beginPairing(with: name, pair) }
                    }
                default: Prompt.show("Link a computer", error.localizedDescription)
                }
            }
        }
    }

    /// Trusting each other isn't syncing yet: says it's linked once it syncs, and why not if it doesn't.
    private var confirmationTask: Task<Void, Never>?
    private func confirm(_ alias: String) {
        confirmationTask?.cancel()
        confirming = alias
        confirmationTask = Task {
            var waited = 0.0
            // A reason that won't clear by itself ends the wait; it stops counting while the app is away.
            while waited < 15, hosts.contains(alias), statuses[alias]?.ok != true, statuses[alias]?.transient != false {
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
                if inForeground { waited += 0.25 }
            }
            guard !Task.isCancelled, confirming == alias else { return }
            confirming = nil
            findTrouble()
            guard hosts.contains(alias) else { return }
            let name = Pairing.displayName(for: alias), state = statuses[alias] ?? .connecting
            if state.ok { return say("Linked with \(name)") }
            Prompt.show("\(name) is added, but isn't syncing yet", LinkTrouble.explain(state, alias: alias))
        }
    }

    /// What the bottom line shows: linking for as long as it lasts, or what just happened.
    var line: Line? {
        if linking { return Line(text: "Linking…", look: .busy) }
        if let confirming { return Line(text: "Connecting to \(Pairing.displayName(for: confirming))…", look: .busy) }
        return toast
    }

    /// Shows a line for `seconds`, or until the next one replaces it.
    func say(_ s: String, _ look: Line.Look = .done, for seconds: Double = 2.5) {
        toast = Line(text: s, look: look)
        AccessibilityNotification.Announcement(s).post()
        toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); if !Task.isCancelled { toast = nil } }
    }
}

/// Each tab owns its stack and scroll position. The system handles the tab bar, keyboard and glass.
struct HistoryView: View {
    @EnvironmentObject var model: Model
    @State private var tab = Tab.recent
    @State private var adding: Adding?
    /// What the Add panel asked for, opened once the panel has gone.
    @State private var next: Adding?
    @State private var photos: [PhotosPickerItem] = []
    @State private var viewing: Clip?
    @State private var linkAfterWelcome = false
    @AppStorage("welcomed") private var welcomed = false

    @State private var searching = false
    @State private var libraryQuery = ""
    @FocusState private var queryFocus: Tab?
    @AppStorage("appearance") private var appearance = Appearance.mixed
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var typeSize

    enum Tab: String, CaseIterable {
        case recent = "Recent", library = "Library", settings = "Settings"
        var symbol: String {
            switch self {
            case .recent: "clock.arrow.circlepath"
            case .library: "square.grid.2x2"
            case .settings: "gearshape"
            }
        }
    }
    enum Adding { case panel, text, photos, files }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { page(.recent) { recent } }
                .tabItem { tabLabel(.recent) }.tag(Tab.recent)
            NavigationStack { page(.library) { LibraryView(query: $libraryQuery, header: shell, quiet: lightHeader ? K.muted : K.quiet) } }
                .tabItem { tabLabel(.library) }.tag(Tab.library)
            NavigationStack { page(.settings) { SettingsView() } }
                .tabItem { tabLabel(.settings) }.tag(Tab.settings)
        }
        .onChange(of: tab) { searching = false; queryFocus = nil }
        .sensoryFeedback(.selection, trigger: tab)
        .sheet(isPresented: shows(.panel), onDismiss: { adding = next; next = nil }) {
            AddPanel(paste: model.paste) { next = $0; adding = nil }
        }
        .sheet(isPresented: shows(.text)) { TextComposer(add: model.addText) }
        .sheet(isPresented: Binding(get: { !welcomed && model.hosts.isEmpty }, set: { if !$0 { welcomed = true } }),
               onDismiss: {
                   if linkAfterWelcome {
                       linkAfterWelcome = false
                       model.requestLink()
                   }
               }) {
            Welcome { linkAfterWelcome = true; tab = .settings }
        }
        .sheet(isPresented: $model.showingLinkSheet) { LinkSheet() }
        .onChange(of: model.linking) { if model.linking { welcomed = true } }
        .photosPicker(isPresented: shows(.photos), selection: $photos, maxSelectionCount: 20,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photos) {
            guard !photos.isEmpty else { return }
            model.addPhotos(photos)
            photos = []
        }
        .fileImporter(isPresented: shows(.files), allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): model.addFiles(urls)
            case .failure: model.say("Couldn't open that file", .failed)
            }
        }
    }

    private func shows(_ a: Adding) -> Binding<Bool> {
        Binding(get: { adding == a }, set: { if !$0, adding == a { adding = nil } })
    }

    private func tabLabel(_ item: Tab) -> some View {
        Label(item.rawValue, systemImage: item.symbol)
    }

    @Environment(\.colorScheme) private var colorScheme
    private var lightHeader: Bool { appearance == .light || (appearance == .system && colorScheme == .light) }
    private var shell: Color { lightHeader ? K.fog : K.frame }
    private var shellText: Color { lightHeader ? K.ink : K.chalk }

    private func page<Content: View>(_ current: Tab, @ViewBuilder content: () -> Content) -> some View {
        let query = current == .recent ? $model.query : $libraryQuery
        let isSearching = current != .settings && (searching || !query.wrappedValue.isEmpty)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !isSearching {
                    ClipMark(size: 25, paper: shellText)
                    Text(current.rawValue)
                        .font(.label(24, relativeTo: .title2)).tracking(-0.8)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if current != .settings {
                        Button { searching = true } label: {
                            Image(systemName: "magnifyingglass").frame(width: 44, height: 44).contentShape(Circle())
                        }.controlGlass().accessibilityLabel("Search")
                        Button { adding = .panel } label: {
                            Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                                .frame(width: 44, height: 44).contentShape(Circle())
                        }.controlGlass(accent: true).accessibilityLabel("Add")
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").accessibilityHidden(true)
                        TextField("Search history", text: query,
                                  prompt: Text(typeSize.isAccessibilitySize ? "Search" : "Search history").foregroundColor(shellText.opacity(0.76)))
                            .font(.read(17)).focused($queryFocus, equals: current)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                            .tint(K.coral)
                            .task(id: searching) {
                                if searching && current == tab { queryFocus = current }
                            }
                        if !query.wrappedValue.isEmpty {
                            Button { query.wrappedValue = ""; searching = true; queryFocus = current } label: {
                                Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                            }.accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.leading, 14).frame(minHeight: 44).controlGlass()
                    Button { query.wrappedValue = ""; searching = false; queryFocus = nil } label: {
                        if typeSize >= .accessibility2 {
                            Image(systemName: "chevron.backward").frame(width: 44, height: 44).contentShape(Rectangle())
                        } else {
                            Text("Cancel").font(.label(16, relativeTo: .body)).lineLimit(1)
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                    }.fixedSize(horizontal: true, vertical: false).accessibilityLabel("Close search")
                }
            }
            .frame(minHeight: 44)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(shellText)
            .buttonStyle(.plain)
            .environment(\.colorScheme, lightHeader ? .light : .dark)
            .padding(.leading, 20).padding(.trailing, 15)
            .padding(.top, heightClass == .compact ? 0 : 5)
            .padding(.bottom, heightClass == .compact ? 4 : 9)
            .background(shell.ignoresSafeArea(edges: .top))
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Brand.background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }

    private var recent: some View {
        List {
            Group {
                if model.query.isEmpty && !searching {
                    if model.hosts.isEmpty && model.clips.isEmpty {
                        LinkHero { model.requestLink() }
                    } else if !model.hosts.isEmpty {
                        ForEach(model.troubles) { TroubleBanner(trouble: $0) { model.relink() } }
                        Computers(hosts: model.hosts, statuses: model.statuses) { model.requestLink() }
                    }
                }
                if !model.transfers.isEmpty {
                    // A first link can queue hundreds, which would push the history off the screen.
                    let moving = model.transfers.sorted { ($0.value.fraction, $0.key) > ($1.value.fraction, $1.key) }
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(moving.prefix(3), id: \.key) { TransferRow(hash: $0.key, transfer: $0.value) }
                        if moving.count > 3 {
                            Text("and \(moving.count - 3) more").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .brandCard()
                }
                if !model.clips.isEmpty && model.hosts.isEmpty && model.query.isEmpty && !searching {
                    Button { model.requestLink() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "laptopcomputer.and.iphone")
                            Text("Link a computer").font(.read(15, relativeTo: .subheadline))
                            Spacer()
                            Image(systemName: "plus").font(.system(size: 14, weight: .medium))
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Brand.muted)
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 19, bottom: 5, trailing: 19))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            ForEach(model.clips, id: \.hash) { c in
                HStack(spacing: 0) {
                    Button { model.copy(c) } label: {
                        ClipRow(clip: c, device: model.devices[c.origin], os: model.os(of: c.origin))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(Pressable())
                    if !c.remote, let path = c.imagePath {
                        Button {
                            model.polish(PolishImage(url: URL(fileURLWithPath: path), redact: true))
                        } label: {
                            Image(systemName: "eye.slash").font(.system(size: 17, weight: .medium))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(Brand.tint)
                            .accessibilityLabel("Redact image")
                    }
                    Button { viewing = c } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .bold)).foregroundStyle(Brand.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).padding(.trailing, -9).accessibilityLabel("Item details")
                }
                .frame(minHeight: 62)
                .overlay(alignment: .top) { Rectangle().fill(Brand.hairline).frame(height: 0.8) }
                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: Brand.radius, style: .continuous))
                .listRowInsets(EdgeInsets(top: 0, leading: 19, bottom: 0, trailing: 19))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .swipeActions { Button("Delete", role: .destructive) { model.delete(c) } }
                .clipMenu(c) { viewing = c }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Brand.background)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            // Before anything is linked, or while a link needs fixing, the card above already says what to do.
            if model.clips.isEmpty && !((model.hosts.isEmpty || !model.troubles.isEmpty) && model.query.isEmpty) {
                ContentUnavailableView {
                    Label {
                        Text(model.query.isEmpty ? "Nothing copied yet" : "No matches")
                    } icon: {
                        Image(systemName: model.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass").accessibilityHidden(true)
                    }
                } description: {
                    Text(model.query.isEmpty ? "Copy something on a linked computer, or tap Add." : "Try other words.")
                }
                .padding(.top, model.query.isEmpty ? 100 : 0)
            }
        }
        .refreshable { model.redialAll() }
        .navigationDestination(item: $viewing) { ClipDetail(clip: $0) }
        .toast(model.line)
    }
}

/// Everything on this iPhone works before a computer is linked.
struct Welcome: View {
    let link: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PrintStrip(height: 145, caption: "KRNL   /   CLIPBUBBLE")
                        .overlay(alignment: .topTrailing) { ClipBadge(size: 52).padding(14) }
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Welcome to ClipBubble").font(.label(32, relativeTo: .largeTitle))
                            .tracking(-1.3).fixedSize(horizontal: false, vertical: true)
                        Text("Keep the things you copy within reach on your iPhone and computer.")
                            .font(.read(17)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(spacing: 0) {
                        point("plus", "Save a clip", "Add text, photos and files here or from the share sheet.")
                        Divider()
                        point("eye.slash", "Share a screenshot", "Tap Redact to cover a name, a picture or any part you draw around.")
                        Divider()
                        point("laptopcomputer.and.iphone", "Copy between devices", "Open ClipBubble on both devices on the same Wi-Fi, then confirm the matching code.")
                    }
                    Link(destination: URL(string: "https://clipbubble.krnl.studio")!) {
                        Label("Get ClipBubble for Mac, Windows or Linux", systemImage: "arrow.up.right")
                            .font(.label(14, relativeTo: .subheadline)).frame(minHeight: 44)
                    }
                }
                .padding(20).padding(.top, 8)
            }
            VStack(spacing: 5) {
                Button { link(); dismiss() } label: {
                    Label("Link a computer", systemImage: "laptopcomputer.and.iphone").frame(maxWidth: .infinity)
                }.buttonStyle(MobileButton())
                Button("Use on this iPhone") { dismiss() }.font(.label(16))
                    .foregroundStyle(Brand.text).frame(minHeight: 44)
            }.padding(.horizontal, 20).padding(.top, 14)
                .overlay(alignment: .top) { Divider() }
        }
        .foregroundStyle(Brand.text)
        .background(Brand.background.ignoresSafeArea())
        .presentationCornerRadius(20)
        .interactiveDismissDisabled()
    }

    private func point(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .frame(width: 25, height: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.label(17))
                Text(detail).font(.read(15, relativeTo: .subheadline)).foregroundStyle(Brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 13).accessibilityElement(children: .combine)
    }
}

struct AddPanel: View {
    let paste: ([NSItemProvider]) -> Void
    let pick: (HistoryView.Adding) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                (size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))) {
                    Text("Add a clip").font(.label(22, relativeTo: .title2)).tracking(-0.65)
                        .foregroundStyle(Brand.text).accessibilityAddTraits(.isHeader)
                    if size < .xxLarge { Spacer() }
                    // The system Paste button reads only when the user presses it, without another prompt.
                    PasteButton(supportedContentTypes: [.image, .fileURL, .url, .plainText, .data]) { providers in
                        paste(providers)
                        Task { @MainActor in dismiss() }
                    }
                    .labelStyle(.titleAndIcon).buttonBorderShape(.capsule).controlSize(.large)
                    .tint(Brand.tint).frame(minHeight: 44)
                }
                (size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))) {
                    option("Text", "text.cursor", .text)
                    option("Photos", "photo.on.rectangle", .photos)
                    option("Files", "folder.fill", .files)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 14)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents(size.isAccessibilitySize ? [.large] : [.height(size >= .xxLarge ? 245 : 184), .large])
        .presentationDragIndicator(.visible)
        .addSheetSurface()
    }

    private func option(_ title: String, _ symbol: String, _ a: HistoryView.Adding) -> some View {
        Button { pick(a) } label: {
            VStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 21, weight: .medium)).foregroundStyle(Brand.text)
                Text(title).font(.label(15, relativeTo: .subheadline)).foregroundStyle(Brand.text)
            }
            .frame(maxWidth: .infinity, minHeight: 84)
            .background(Brand.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Brand.hairline, lineWidth: 0.5))
        }
        .buttonStyle(Pressable())
    }
}

struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.68 : 1)
    }
}

extension View {
    /// The short "Copied" line, just above the tab bar.
    func toast(_ line: Line?) -> some View {
        overlay(alignment: .bottom) {
            if let line {
                Label {
                    Text(line.text).contentTransition(.opacity)
                } icon: {
                    switch line.look {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(K.pearl)
                    case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(K.apricot)
                    case .busy: ProgressView().controlSize(.small).tint(.white)
                    }
                }
                .font(.label(15, relativeTo: .subheadline))
                .foregroundStyle(K.sheet)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(K.frame, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(K.smoke))
                .padding(.horizontal, 16).padding(.bottom, 10)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: line)
    }

}

/// Type or paste a note to add to the history.
struct TextComposer: View {
    let add: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saveFailed = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .font(.read(17)).foregroundStyle(Brand.text)
                .focused($focused)
                .padding(.horizontal, 12)
                .scrollContentBackground(.hidden)
                .background(Brand.background)
                .navigationTitle("New text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            if add(text) { dismiss() } else { saveFailed = true }
                        }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .onAppear { focused = true }
                .alert("Couldn't add that text", isPresented: $saveFailed) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(text.utf8.count > Sync.maxText ? "This text is too long. Shorten it and try again." : "Try saving your draft again.")
                }
        }
        .presentationDetents([.medium, .large])
    }
}

/// A photo or video copied somewhere that outlives the picker.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(received.file.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: received.file, to: dest)
                return PickedFile(url: dest)
            } catch {
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
        }
    }
}

/// Before anything is linked: what ClipBubble does and the one thing to do next.
struct LinkHero: View {
    let link: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PrintStrip(height: 134, caption: "KRNL   /   CLIPBUBBLE")
            Text("Your clipboard").font(.label(30, relativeTo: .title)).tracking(-1.1)
                .accessibilityAddTraits(.isHeader)
            Text("Tap Add to save text, a photo or a file. Tap a saved item to copy it again.")
                .font(.read(16)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 4)
            Label("Copy between devices", systemImage: "laptopcomputer.and.iphone")
                .font(.label(17))
            Text("Open ClipBubble on a nearby Mac, Windows or Linux computer to sync your clips.")
                .font(.read(15, relativeTo: .subheadline)).foregroundStyle(Brand.muted)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: link) {
                Label("Link a computer", systemImage: "plus").frame(maxWidth: .infinity)
            }.buttonStyle(MobileButton())
        }
        .foregroundStyle(Brand.text)
        .padding(.vertical, 12)
    }
}

/// Keep the clipboard in view. Expand the connection summary for individual machines.
struct Computers: View {
    let hosts: [String]
    let statuses: [String: LinkState]
    let link: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Circle().fill(live > 0 ? Brand.success : Brand.tint).frame(width: 7, height: 7)
                        Text(summary).font(.read(14, relativeTo: .subheadline))
                            .multilineTextAlignment(.leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer(minLength: 0)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .foregroundStyle(Brand.muted)
                .accessibilityHint(expanded ? "Hide computers" : "Show computers")
                Button(action: link) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                        Text("Link").font(.label(14, relativeTo: .subheadline)).fixedSize()
                    }.frame(minWidth: 48, minHeight: 44).contentShape(Rectangle())
                }.foregroundStyle(Brand.text).accessibilityLabel("Link a computer")
            }.buttonStyle(.plain)
            if expanded {
                ForEach(hosts, id: \.self) { h in
                    HostRow(alias: h, state: statuses[h])
                }.padding(.bottom, 6)
            }
        }
    }

    private var live: Int { hosts.filter { statuses[$0]?.ok == true }.count }

    private var summary: String {
        if live == hosts.count, let first = hosts.first {
            return live == 1 ? "Syncing with \(HostRow(alias: first, state: statuses[first]).name)" : "Syncing with \(live) computers"
        }
        // Nothing linked directly can be reached: most often this iPhone is on another network.
        if live == 0, let offline = hosts.first(where: {
            if DirectPeers.isDirect($0), case .offline? = statuses[$0] { true } else { false }
        }), let state = statuses[offline] { return state.phoneText(for: offline) }
        return "\(live) of \(hosts.count) computers online"
    }
}

/// A computer that won't sync until you do something about it, said plainly above the cards.
struct TroubleBanner: View {
    let trouble: LinkTrouble
    let relink: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            IconTile(symbol: "exclamationmark.triangle.fill", color: K.apricot, size: 40, filled: true).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(trouble.title).font(.label(16))
                Text(trouble.detail).font(.read(15, relativeTo: .subheadline)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
                Button {
                    if trouble.relink { relink() } else { SyncEngine.shared.redial(trouble.alias) }
                } label: {
                    Text(trouble.relink ? "Link again" : "Try again")
                }
                .buttonStyle(MobileButton(compact: true))
            }
            Spacer(minLength: 0)
        }
        .brandCard()
    }
}

struct HostRow: View {
    let alias: String
    let state: LinkState?

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: icon, color: state?.ok == true ? K.pearl : K.apricot, size: 30, filled: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.label(15, relativeTo: .subheadline))
                Group {
                    if case .offline? = state {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in Text(subtitle) }
                    } else {
                        Text(subtitle)
                    }
                }
                .font(.read(12, relativeTo: .caption)).foregroundStyle(Brand.muted)
            }
            Spacer()
            if stuck {
                Button("Retry") { SyncEngine.shared.redial(alias) }.buttonStyle(.borderless).font(.caption.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            Circle().fill(state?.ok == true ? Brand.success : Brand.tint).frame(width: 8, height: 8).accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .onChange(of: state) {
            if !DirectPeers.isDirect(alias), case .live(let h) = state { Self.remember(h.name, for: alias) }
        }
    }

    /// A laptop for a Mac, a PC for Windows and a desktop for Linux, as in Nearby Computers.
    var icon: String {
        var os: String?
        if case .live(let h) = state { os = h.os }
        if os == nil, DirectPeers.isDirect(alias) { os = DirectPeers.deviceId(from: alias).flatMap { DirectPeers.peer(id: $0) }?.os }
        return ComputerOS.symbol(os)
    }

    var subtitle: String {
        if case .live? = state { return "Linked" }
        return state?.phoneText(for: alias) ?? "Connecting…"
    }

    var stuck: Bool {
        switch state {
        case nil, .connecting?, .live?: return false
        default: return true
        }
    }

    var name: String {
        if case .live(let h) = state { return Pairing.displayName(for: alias, reportedName: h.name) }
        return Pairing.displayName(for: alias)
    }

    /// The computer's own name, shown while it's offline instead of its address.
    static func remember(_ name: String, for alias: String) { Platform.defaults.set(name, forKey: "sync.name.\(alias)") }
}

struct ClipRow: View {
    let clip: Clip
    let device: String?
    var os: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var title: String {
        if clip.kind == "file" {
            return clip.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        }
        if clip.kind == "image" { return clip.source == "Screenshot" ? "Screenshot" : "Image" }
        if let link = clip.webPreview { return link.host + link.path }
        return clip.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(spacing: 11) {
            if let path = clip.imagePath, !clip.remote {
                FillThumb(path).frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Brand.hairline, lineWidth: 0.7))
            } else if !typeSize.isAccessibilitySize {
                Image(systemName: looksLikeCode ? "chevron.left.forwardslash.chevron.right" : icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(clip.look == .link ? Brand.tint : Brand.text)
                    .frame(width: 38, height: 38).background(Brand.wash, in: RoundedRectangle(cornerRadius: 9))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(looksLikeCode ? .fact(14) : .label(16, relativeTo: .body))
                    .tracking(looksLikeCode ? 0 : -0.35)
                    .foregroundStyle(Brand.text).lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                    .multilineTextAlignment(.leading)
                (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1)) : AnyLayout(HStackLayout(spacing: 5))) {
                    if !typeSize.isAccessibilitySize, let os, os != "ios" { Image(systemName: ComputerOS.symbol(os)) }
                    Text(device ?? (clip.remote ? "On computer" : (clip.source.isEmpty || clip.source == title ? "This iPhone" : clip.source)))
                        .lineLimit(1)
                    if !typeSize.isAccessibilitySize { Text("·") }
                    Text(clip.created, format: .relative(presentation: .named, unitsStyle: .abbreviated)).lineLimit(1).layoutPriority(1)
                }.font(.read(13, relativeTo: .footnote)).foregroundStyle(Brand.muted)
            }
        }
        .frame(minHeight: 44).padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.spoken)
        .accessibilityValue([device ?? clip.source, clip.created.formatted(.relative(presentation: .named))].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHint(clip.remote ? "Gets it from the computer" : "Copies it")
    }

    private var looksLikeCode: Bool { clip.isCodeSnippet }

    private var icon: String { clip.remote ? "icloud.and.arrow.down" : clip.look.symbol }
}

struct SettingsView: View {
    @EnvironmentObject var model: Model
    @State private var confirmClear = false
    @State private var removing: String?
    @AppStorage("appearance") private var appearance = Appearance.mixed
    @Environment(\.dynamicTypeSize) private var size

    private var themePicker: some View {
        Picker("Appearance", selection: $appearance) {
            ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue) }
        }
        .accessibilityLabel("Appearance")
    }

    private var computers: some View {
        Section {
            ForEach(model.hosts, id: \.self) { h in HostRow(alias: h, state: model.statuses[h]) }
                .onDelete { removing = $0.first.map { model.hosts[$0] } }
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            Button { model.requestLink() } label: {
                Label { Text("Link a computer").foregroundStyle(Brand.text) } icon: {
                    IconTile(symbol: "plus", color: K.pearl, filled: true)
                }
            }
        } header: { Text("COMPUTERS").font(.fact(12)).tracking(0.5) } footer: {
            Text(model.hosts.isEmpty ? "Open ClipBubble on a computer on the same Wi-Fi." : "Swipe left to remove a computer.").settingsNote()
        }
        .listRowBackground(Color.clear)
    }

    private var appearanceSection: some View {
        Section {
            if size.isAccessibilitySize {
                themePicker.pickerStyle(.menu)
            } else {
                themePicker.pickerStyle(.segmented).labelsHidden()
            }
        } header: { Text("APPEARANCE").font(.fact(12)).tracking(0.5) }
        .listRowBackground(Color.clear)
    }

    private var clipboardSettings: some View {
        Section {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text("In Settings, go to General → Keyboard → Keyboards → Add New Keyboard and choose ClipBubble.")
                    Text("Enable Allow Full Access for history and sync. ClipBubble never records what you type.")
                    Button { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) } label: {
                        Label("Open Settings", systemImage: "arrow.up.forward.app")
                            .font(.label(15, relativeTo: .subheadline)).frame(minHeight: 44)
                    }.buttonStyle(.borderless)
                }.settingsNote()
            } label: {
                Label { Text("Set up the keyboard") } icon: { IconTile(symbol: "keyboard.fill", color: K.apricot, filled: true) }
            }
            Button(role: .destructive) { confirmClear = true } label: {
                Label { Text("Clear history") } icon: { IconTile(symbol: "trash.fill", color: K.scarlet, filled: true) }
            }
        } header: { Text("CLIPBOARD").font(.fact(12)).tracking(0.5) }
        .listRowBackground(Color.clear)
    }

    private var support: some View {
        Section {
            (size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 20))) {
                Link("Help and support", destination: URL(string: "https://clipbubble.krnl.studio/support")!)
                    .frame(minHeight: 44)
                Link("Privacy policy", destination: URL(string: "https://clipbubble.krnl.studio/privacy")!)
                    .frame(minHeight: 44)
            }
            .font(.label(14, relativeTo: .subheadline)).buttonStyle(.borderless)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            .listRowSeparator(.hidden)
        } footer: {
            Text("ClipBubble \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") · 7 days of local history").settingsNote()
        }
        .listRowBackground(Color.clear)
    }

    var body: some View {
        Group {
            List {
                computers
                appearanceSection
                clipboardSettings
                support
            }
            .listStyle(.plain)
            .listSectionSpacing(.compact)
            .contentMargins(.horizontal, 2, for: .scrollContent)
            .contentMargins(.top, 0, for: .scrollContent)
            .environment(\.defaultMinListRowHeight, 50)
            .brandForm()
            .toast(model.line)
            .confirmationDialog("Clear your history here and on your linked devices?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear history", role: .destructive) { model.clearHistory() }
            }
            .confirmationDialog("Stop syncing with this computer?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button("Remove", role: .destructive) { if let removing { model.remove(removing) } }
            } message: {
                Text("To also take this iPhone's access away, unlink it in ClipBubble on the computer.")
            }
        }
    }
}

private extension View {
    func settingsNote() -> some View {
        font(.read(14, relativeTo: .footnote))
            .foregroundStyle(Brand.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct LinkSheet: View {
    @EnvironmentObject private var model: Model
    @State private var scanning = false
    @State private var scanFailed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let verification = model.verification {
                        verificationCard(verification)
                    } else if model.linking {
                        HStack {
                            ProgressView()
                            Text("Linking…")
                            Spacer()
                            Button("Cancel", action: model.cancelPairing).buttonStyle(.borderless)
                        }
                    } else {
                        let computers = model.nearby.filter { $0.os != "ios" }
                        if computers.isEmpty {
                            Searching()
                        }
                        ForEach(computers) { computer in
                            computerRow(computer)
                        }
                    }
                } header: {
                    Text("NEARBY COMPUTERS").font(.fact(12)).tracking(0.5).foregroundStyle(Brand.muted)
                } footer: {
                    if !model.linking {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Use the same Wi-Fi", systemImage: "wifi").font(.label(15, relativeTo: .subheadline)).foregroundStyle(Brand.text)
                            Text("Open ClipBubble on your computer. Once linked, both devices share new clips and recent history.")
                                .settingsNote()
                        }.padding(.vertical, 4)
                    }
                }
                .listRowBackground(Color.clear)

                Section {
                    Button {
                        scanFailed = !DataScannerViewController.isSupported
                        scanning = !scanFailed
                    } label: {
                        Label { Text("Scan QR Code").foregroundStyle(.primary) } icon: { IconTile(symbol: "qrcode.viewfinder", color: K.pearl, filled: true) }
                    }
                    if scanFailed {
                        Text("Use the Camera app to scan the code, or allow camera access for ClipBubble in Settings.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    DisclosureGroup {
                        NavigationLink { ManualLink() } label: {
                            Label("Enter a user and address", systemImage: "terminal")
                        }
                    } label: {
                        Label { Text("Advanced (SSH)").foregroundStyle(Brand.text) } icon: { IconTile(symbol: "terminal", color: K.fog, filled: true) }
                    }
                } header: {
                    Text("OTHER WAYS TO LINK").font(.fact(12)).tracking(0.5).foregroundStyle(Brand.muted)
                }
                .listRowBackground(Color.clear)
                .disabled(model.linking)
            }
            .listStyle(.plain)
            .contentMargins(.horizontal, 4, for: .scrollContent)
            .environment(\.defaultMinListRowHeight, 54)
            .brandForm()
            .navigationTitle("Link a computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !model.linking {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { model.showingLinkSheet = false }
                    }
                }
            }
            .sheet(isPresented: $scanning) { scanner }
        }
        .interactiveDismissDisabled(model.linking)
    }

    private func computerRow(_ computer: DiscoveredPeer) -> some View {
        let alias = DirectPeers.alias(for: computer.id)
        let linked = model.statuses[alias]?.ok == true
        return HStack(spacing: 12) {
            Image(systemName: ComputerOS.symbol(computer.os))
                .font(.system(size: 18, weight: .medium)).foregroundStyle(Brand.text)
                .frame(width: 44, height: 44)
                .background(Brand.wash, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(computer.name).font(.label(16))
                Text(ComputerOS.name(computer.os))
                    .font(.fact(12)).foregroundStyle(Brand.muted)
            }
            Spacer()
            if linked {
                Label("Linked", systemImage: "checkmark").font(.label(13)).foregroundStyle(Brand.success)
            } else {
                Button("Link") { model.pairNearby(computer) }
                    .buttonStyle(MobileButton(compact: true))
                    .accessibilityLabel("Link \(computer.name)")
            }
        }
        .padding(.vertical, 1)
    }

    private func verificationCard(_ verification: Model.Verification) -> some View {
        VStack(spacing: 12) {
            if let code = verification.code {
                Text("Confirm this code on \(verification.name)").font(.headline)
                Text(code)
                    .font(.fact(40)).minimumScaleFactor(0.65).lineLimit(1)
                    .foregroundStyle(Brand.tint)
                    .accessibilityLabel(code.filter(\.isNumber).map(String.init).joined(separator: " "))
                Text("Tap Allow on your computer.").foregroundStyle(.secondary)
            } else {
                ProgressView()
                Text("Connecting to \(verification.name)…").font(.headline)
            }
            Button("Cancel", action: model.cancelPairing).buttonStyle(.bordered)
                .padding(.top, 4)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private var scanner: some View {
        NavigationStack {
            Scanner(found: { url in scanning = false; model.open(url) },
                    failed: { scanning = false; scanFailed = true })
                .ignoresSafeArea()
                .overlay(alignment: .bottom) {
                    Text("Point the camera at the pairing code shown in ClipBubble on your computer.")
                        .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                        .padding(20)
                }
                .navigationTitle("Scan QR Code").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
        }
    }
}

struct Searching: View {
    var body: some View {
        HStack(spacing: 14) {
            ClipBadge(size: 42)
            Text("Looking for nearby computers…").font(.label(16))
                .foregroundStyle(Brand.text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            ProgressView().tint(Brand.tint)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}

/// For a computer the QR code can't reach (a server, another network), add this iPhone's SSH key.
struct ManualLink: View {
    @EnvironmentObject var model: Model
    @State private var alias = ""
    @State private var publicLine: String?

    var body: some View {
        Form {
            Section {
                if let publicLine {
                    Text(publicLine).font(.caption.monospaced()).textSelection(.enabled)
                    Button { UIPasteboard.general.string = publicLine; model.say("Key copied") } label: {
                        Label("Copy this iPhone's key", systemImage: "doc.on.doc")
                    }
                } else {
                    Text("This iPhone's SSH key is unavailable. Unlock the iPhone and try again.")
                    Button("Try again") { publicLine = Keys.publicLine }
                }
            } header: { Text("1. Add this key on the computer") } footer: {
                Text("Add it as a line in ~/.ssh/authorized_keys, with SSH turned on there and ClipBubble installed. A key added this way can do anything your account can, so link with the code when you can.")
            }
            Section {
                HStack {
                    TextField("you@computer.local", text: $alias)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .onSubmit(add)
                    Button("Link", action: add).disabled(SSHTarget(trimmed) == nil)
                }
            } header: { Text("2. Enter its user and address") }
        }
        .brandForm()
        .navigationTitle("Link by hand")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { publicLine = Keys.publicLine }
        .toast(model.line)
    }

    private var trimmed: String { alias.trimmingCharacters(in: .whitespaces) }

    private func add() {
        guard SSHTarget(trimmed) != nil else { return }
        model.add(trimmed)
        model.say("Linking with \(trimmed)…")
        alias = ""
    }
}

/// The camera, looking for a computer's pairing code.
struct Scanner: UIViewControllerRepresentable {
    let found: (URL) -> Void
    let failed: () -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let v = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        v.delegate = context.coordinator
        // Unavailable means the camera is denied or busy; the sheet closes and Settings says what to do.
        let denied = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))
        if denied || (try? v.startScanning()) == nil {
            DispatchQueue.main.async(execute: failed)
        }
        return v
    }

    func updateUIViewController(_ v: DataScannerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (URL) -> Void
        private var done = false
        init(found: @escaping (URL) -> Void) { self.found = found }

        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items {
                guard !done, let v = b.payloadStringValue, let url = URL(string: v), Pairing.QRRoute(url) != nil else { continue }
                done = true
                found(url)
            }
        }
    }
}
