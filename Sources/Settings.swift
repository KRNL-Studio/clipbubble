import AppKit
import SwiftUI

/// Settings → Sync over SSH: computers linked with Add a computer, then one switch per host in ~/.ssh/config, each with
/// its live status and the one action that fixes what's wrong.
struct SyncSettings: View {
    @ObservedObject var model: Model
    @State private var configHosts: [String] = []
    @State private var peers: [Peer] = Peers.all
    @State private var enabled = Set(SyncEngine.enabledHosts.filter { !DirectPeers.isDirect($0) })
    @State private var setup: [String: String] = [:]   // progress or result text per host
    @State private var installing: Set<String> = []
    @State private var adding = false
    @State private var relink: Peer?
    @State private var checking: String?

    private var hosts: [String] { peers.map(\.alias) + configHosts.filter { h in !peers.contains { $0.alias == h } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Copy on one machine, paste on another. Works with ClipBubble on your other Macs, Linux and Windows machines, and your iPhone.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
            PhonePairing()
            HStack(spacing: 10) {
                SettingIcon(symbol: "desktopcomputer", tint: .green)
                Text("Another computer").font(.system(size: 13, weight: .medium))
                Spacer(minLength: 8)
                Button(adding ? "Cancel" : "Add a computer…") { relink = nil; adding.toggle() }.controlSize(.small)
            }
            .padding(.vertical, 5)
            if adding {
                AddComputer(relinking: relink, taken: configHosts) { peer, start in
                    adding = false
                    relink = nil
                    peers = Peers.all
                    if start { enabled.insert(peer.alias); SyncEngine.shared.enableOrRetry(peer.alias) }
                    else { SyncEngine.shared.redial(peer.alias) }
                }
                .padding(.leading, 34).padding(.bottom, 6)
            }
            ForEach(hosts, id: \.self) { host in hostRow(host) }
            if hosts.isEmpty {
                Text("Computers you add show up here, along with any hosts in ~/.ssh/config.")
                    .font(.read(12)).foregroundStyle(.secondary)
            }
            Text("This Mac shows up as \(SyncEngine.shared.name). Files up to 25 MB move on their own. Password-manager copies never leave this Mac.")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
            if let id = HostIdentity.mine {
                Text("This Mac's identity: \(id)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                    .textSelection(.enabled).padding(.top, 2)
            }
        }
        .onAppear {
            configHosts = SSHConfig.hosts().filter { !DirectPeers.isDirect($0) }
            peers = Peers.all
            enabled = Set(SyncEngine.enabledHosts.filter { !DirectPeers.isDirect($0) })
        }
    }

    private func hostRow(_ host: String) -> some View {
        let peer = peers.first { $0.alias == host }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                SettingIcon(symbol: peer == nil ? "server.rack" : "desktopcomputer", tint: .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer?.name ?? host).font(.system(size: 13, weight: .medium))
                    if enabled.contains(host) {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let state = model.syncPaused ? nil : model.links[host]
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Circle().fill(state?.ok == true ? Color.green : state == nil ? Color.gray : Color.orange)
                                    .frame(width: 6, height: 6)
                                Text(model.syncPaused ? "Paused" : state?.text ?? "Connecting…").fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    } else if let peer {
                        Text("Off. Connects as \(peer.user)@\(peer.host)").font(.read(12)).foregroundStyle(.secondary)
                    }
                    if let note = setup[host] {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if enabled.contains(host), !model.syncPaused { action(host, peer: peer, state: model.links[host]) }
                Toggle("", isOn: Binding(get: { enabled.contains(host) }, set: { on in
                    // A host from ~/.ssh/config counts as a linked device once it's on.
                    if on, peer == nil, !Tier.mayLink(LinkedDevices.ssh(host)) { return MainMenu.openPage(.pro) }
                    if on { enabled.insert(host) } else { enabled.remove(host) }
                    SyncEngine.shared.setHost(host, on: on)
                }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            if checking == host {
                IdentityCheck(alias: host, peer: peer) { trusted in
                    checking = nil
                    peers = Peers.all
                    if trusted { SyncEngine.shared.redial(host) }
                }
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 5)
        .contextMenu {
            if let peer {
                Button("Link again…") { relink = peer; adding = true }
                Button("Remove \(peer.name)") {
                    SyncEngine.shared.setHost(peer.alias, on: false)
                    enabled.remove(peer.alias)
                    Peers.remove(peer.alias)
                    peers = Peers.all
                }
            }
        }
    }

    /// The one button that fixes what's wrong, if there's something to press.
    @ViewBuilder private func action(_ host: String, peer: Peer?, state: LinkState?) -> some View {
        switch state {
        case .notInstalled?:
            Button("Set up") { install(host) }.controlSize(.small).disabled(installing.contains(host))
        case .versionMismatch(let h)? where h.os == "linux":
            Button("Update") { install(host) }.controlSize(.small).disabled(installing.contains(host))
        case .live(let h)? where RemoteSetup.isOutdated(h):
            Button("Update") { install(host) }.controlSize(.small).disabled(installing.contains(host))
        case .unknownHost?:
            Button("Check identity…") { checking = host }.controlSize(.small)
        case .hostKeyChanged?, .needsKeyAuth?:
            if let peer { Button("Link again…") { relink = peer; adding = true }.controlSize(.small) }
            else { Button("Try again") { SyncEngine.shared.redial(host) }.controlSize(.small) }
        case .unresolved?, .refused?, .appNotRunning?:
            Button("Try again") { SyncEngine.shared.redial(host) }.controlSize(.small)
        default:
            EmptyView()
        }
    }

    private func install(_ host: String) {
        installing.insert(host)
        RemoteSetup.run(host, progress: { setup[host] = $0 }, done: { r in
            installing.remove(host)
            setup[host] = r.text
            if case .otherOS = r { NSWorkspace.shared.open(RemoteSetup.releases) }
            SyncEngine.shared.redial(host)
        })
    }
}

/// Add a computer: type the address and code the other computer shows, check who answered, then choose to sync.
struct AddComputer: View {
    /// Linking a computer again keeps its name in ClipBubble, and replaces its key only because you asked.
    let relinking: Peer?
    let taken: [String]
    let done: (Peer, Bool) -> Void
    @State private var address = ""
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    @State private var found: Peer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let found {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ready to link with \(found.name)").font(.system(size: 12, weight: .semibold))
                    detail("Connects as \(found.summary).")
                    if let id = fingerprint(found.hostKey) {
                        detail("Its identity is \(id). It should match the one in ClipBubble's settings on \(found.name).")
                    } else {
                        detail("It didn't send its identity, so you'll be asked to check it the first time it connects.")
                    }
                    detail("That key can only run ClipBubble there: no shell, no files, no forwarding.")
                    detail("Syncing shares what you copy, plus screenshots and downloads if they're on above. Nothing syncs until you start it.")
                }
                HStack {
                    Button("Start syncing") { finish(found, start: true) }.keyboardShortcut(.defaultAction)
                    Button("Not now") { finish(found, start: false) }
                }
                .controlSize(.small)
            } else {
                detail(relinking.map { "On \($0.name), open ClipBubble → Devices → Advanced → Link iPhone (SSH)…, then enter what it shows." }
                       ?? "On the other computer, open ClipBubble → Devices → Advanced → Link iPhone (SSH)…, then enter what it shows. On Linux without a desktop, run clipbubble --pair there.")
                HStack(spacing: 6) {
                    TextField("Address, like rohits-mac.local", text: $address).frame(minWidth: 170)
                    TextField("Code", text: $code).frame(width: 96)
                    Button(busy ? "Linking…" : "Link") { link() }
                        .disabled(busy || LinkClient.target(address: address, code: code) == nil)
                }
                .textFieldStyle(.roundedBorder).controlSize(.small)
                if let error { Text(error).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                detail("This uses ClipBubble's own key, \(Peers.keyDisplay), and leaves ~/.ssh/config alone. Only the public half is sent.")
            }
        }
        .onAppear { if let relinking { address = relinking.host } }
    }

    private func detail(_ s: String) -> some View {
        Text(s).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func link() {
        // Free links one device. Linking the same computer again is fine.
        let same = Peers.all.contains { $0.host.caseInsensitiveCompare(LinkClient.target(address: address, code: code)?.hosts.first ?? "") == .orderedSame }
        if relinking == nil, !same, !Tier.mayLinkAnother {
            error = "Free ClipBubble links one device. Unlink the one you have, or get ClipBubble Pro to link them all."
            return MainMenu.openPage(.pro)
        }
        busy = true
        error = nil
        Task { @MainActor in
            do {
                let (host, a) = try await LinkClient.link(address: address, code: code)
                let alias = relinking?.alias ?? Peers.freeAlias(for: a.name, taken: taken)
                found = Peer(alias: alias, name: a.name, user: a.user, host: host, hostKey: a.hostKey)
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func finish(_ p: Peer, start: Bool) {
        Peers.save(p)
        SyncLog.write("linked \(p.alias) as \(p.user)@\(p.host)")
        done(p, start)
    }
}

/// Unknown host: shows the identity its SSH server presents, to compare with what that computer shows, before trusting it.
struct IdentityCheck: View {
    let alias: String
    let peer: Peer?
    let done: (Bool) -> Void
    @State private var scanned: (entry: String, key: String)?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let scanned, let id = fingerprint(scanned.key) {
                Text("It says its identity is").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(id).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                Text("On that computer, ClipBubble shows its identity under Devices → Advanced. Trust it only if they match.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("They match, trust it") { trust(scanned) }
                    Button("Cancel") { done(false) }
                }
                .controlSize(.small)
            } else if failed {
                Text("Couldn't ask it for its identity. Check that it's on and reachable, then try again.")
                    .font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Button("Close") { done(false) }.controlSize(.small)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task {
            let result = await Task.detached { [alias, peer] in
                peer.map { HostIdentity.scan(host: $0.host) } ?? HostIdentity.scan(alias)
            }.value
            if let result { scanned = result } else { failed = true }
        }
    }

    private func trust(_ s: (entry: String, key: String)) {
        if var p = peer {
            p.hostKey = s.key
            Peers.save(p)
        } else {
            do { try HostIdentity.trust(s.entry) } catch { failed = true; scanned = nil; return }
        }
        done(true)
    }
}

/// Settings → Sync over SSH → iPhone: shows a QR code for the ClipBubble iPhone app to scan, and the address and code
/// another computer types into Add a computer.
struct PhonePairing: View {
    @EnvironmentObject private var nav: AppNav
    @State private var server: PairingServer?
    @State private var qr: NSImage?
    @State private var note: String?
    @State private var phones: [(name: String, key: String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                SettingIcon(symbol: "iphone", tint: .green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("iPhone").font(.system(size: 13, weight: .medium))
                    if let note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 8)
                Button(server == nil ? "Link iPhone (SSH)…" : "Done") { server == nil ? start() : stop() }.controlSize(.small)
            }
            if let qr, let server {
                Image(nsImage: qr).interpolation(.none).resizable().frame(width: 150, height: 150)
                    .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 8)).padding(.leading, 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Linking another computer instead? In its Add a computer…, enter")
                    HStack(spacing: 14) {
                        Text(server.typedAddress).font(.system(size: 12, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                        Text(LinkCode.display(server.shortCode)).font(.system(size: 12, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    }
                }
                .font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 34)
            }
            ForEach(phones, id: \.key) { p in
                HStack {
                    Text(p.name).font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 34)
                    Spacer(minLength: 8)
                    Button("Unlink") { unlink(p.key) }.controlSize(.small)
                }
            }
        }
        .padding(.vertical, 5)
        .onAppear { phones = AuthorizedKeys.phones() }
        .onReceive(nav.windowVisibility) { if !$0 { stop() } }
        .onDisappear(perform: stop)
    }

    private func unlink(_ key: String) {
        do {
            try AuthorizedKeys.remove(key: key)
            SyncEngine.shared.dropPhones()
            phones = AuthorizedKeys.phones()
        } catch {
            note = "Couldn't unlink it: \(error.localizedDescription)"
        }
    }

    private func start() {
        guard PairingServer.remoteLoginOn() else {
            note = "Turn on Remote Login first, in System Settings → General → Sharing."
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!)
            return
        }
        let s = PairingServer()
        s.onReady = { qr = PairingServer.qr($0); note = "Scan with the iPhone's Camera, or in ClipBubble on the iPhone. Same Wi-Fi as this Mac." }
        s.onPaired = { name in qr = nil; server = nil; phones = AuthorizedKeys.phones(); confirm(name) }
        s.onGaveUp = { qr = nil; server = nil; note = "Too many wrong codes. Choose Link iPhone (SSH)… for a new code." }
        s.onLimit = {
            note = "Free ClipBubble links one device, so that one wasn't added. Unlink the one you have, or get ClipBubble Pro."
            MainMenu.openPage(.pro)
        }
        server = s
        s.start()
    }

    /// Its key is added, but that says nothing about whether SSH lets it in. Only the phone connecting does.
    private func confirm(_ name: String) {
        note = "Added \(name). Waiting for it to connect…"
        LinkHealth.shared.checkSSH()
        let added = Platform.defaults.double(forKey: "sync.phonePaired")
        Task { @MainActor in
            for _ in 0..<Int(LinkHealth.phoneGrace) {
                try? await Task.sleep(for: .seconds(1))
                if Platform.defaults.double(forKey: "sync.phoneSeen") >= added {
                    note = "Linked \(name), and it's syncing. It syncs whenever ClipBubble is open there."
                    return LinkHealth.shared.refresh()
                }
            }
            LinkHealth.shared.refresh()
            note = "\(name) was added but couldn't connect. " + (LinkHealth.shared.issues.first { !$0.id.hasPrefix("link:") }?.detail ?? "Open ClipBubble on it, on the same Wi-Fi.")
        }
    }

    private func stop() {
        server?.stop()
        server = nil
        qr = nil
    }
}

// MARK: - Building blocks

/// Fills shared by the window's cards. Light mode keeps the crisp white of System Settings; dark mode lifts the
/// card a step above the window, rather than sinking it into a darker well as controlBackgroundColor does.
enum Surface {
    static let card = Color(nsColor: NSColor(name: "ClipBubbleCard") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(K.hover) : NSColor(K.white)
    })
}

struct SettingsPage<Content: View>: View {
    let page: AppPage
    @ViewBuilder let content: () -> Content
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(page.title).font(.label(30)).tracking(-1.25).accessibilityAddTraits(.isHeader)
                    Text(page.blurb).font(.read(14)).foregroundStyle(look.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .frame(maxWidth: 670, alignment: .leading)
            .padding(.horizontal, 28).padding(.top, 27).padding(.bottom, 30)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(ClipButton())
        .scrollIndicators(.automatic)
    }
}

struct SettingsCard<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder let content: () -> Content
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title.uppercased()).font(.fact()).tracking(0.55).foregroundStyle(look.muted)
                    .accessibilityAddTraits(.isHeader)
            }
            Rectangle().fill(look.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 1) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
            if let footer {
                Text(footer).font(.read(12)).foregroundStyle(look.muted)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
            }
        }
    }
}

struct SettingIcon: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 22
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let normal = scheme == .dark ? K.ash : K.muted
        let accent = tint == .red ? (scheme == .dark ? K.scarlet : K.danger)
            : (tint == .orange ? (scheme == .dark ? K.coral : K.focus) : normal)
        Image(systemName: symbol).font(.system(size: size * 0.64, weight: .medium))
            .foregroundStyle(accent)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Icon, title and an optional line under it, with a control on the right.
struct SettingRow<Trailing: View>: View {
    let icon: String
    var tint: Color = .gray
    let title: String
    var detail: String? = nil
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            SettingIcon(symbol: icon, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.label(14))
                if let detail {
                    Text(detail).font(.read(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.vertical, 6)
    }
}

struct ToggleRow: View {
    let icon: String
    var tint: Color = .gray
    let title: String
    var detail: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(icon: icon, tint: tint, title: title, detail: detail) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }
}

/// A feature that needs a folder or a permission: its switch, where it looks, and whether macOS lets it.
struct PermissionRow<Extra: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let folder: URL?
    let note: String?
    let ok: Bool?
    @Binding var isOn: Bool
    let fix: () -> Void
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingIcon(symbol: icon, tint: tint).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.label(14))
                if let folder {
                    Text((folder.path as NSString).abbreviatingWithTildeInPath)
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if let note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 6) {
                    switch ok {
                    case .some(true): Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .some(false):
                        Label("No access", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Button("Fix", action: fix).buttonStyle(.link)
                    case .none:
                        if isOn { Text("Checking…").foregroundStyle(.secondary) }
                        else { Label("Off", systemImage: "minus.circle").foregroundStyle(.tertiary) }
                    }
                }
                .font(.system(size: 11, weight: .medium)).labelStyle(.titleAndIcon)
                extra()
            }
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
        .padding(.vertical, 6)
    }
}

struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 34) }
}

/// Open panels, alerts and the like, as sheets on the ClipBubble window when it's open.
enum Dialogs {
    static var window: NSWindow? { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.titled) } }

    static func open(_ panel: NSOpenPanel, done: @escaping (URL) -> Void) {
        let finish: (NSApplication.ModalResponse) -> Void = { r in if r == .OK, let url = panel.url { done(url) } }
        if let w = window { panel.beginSheetModal(for: w, completionHandler: finish) } else {
            NSApp.activate(ignoringOtherApps: true)
            finish(panel.runModal())
        }
    }

    static func confirm(_ title: String, _ info: String, ok: String, done: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: ok)
        alert.addButton(withTitle: "Cancel")
        if let w = window {
            alert.beginSheetModal(for: w) { if $0 == .alertFirstButtonReturn { done() } }
        } else if alert.runModal() == .alertFirstButtonReturn { done() }
    }

    static func show(_ error: Error) {
        let alert = NSAlert(error: error)
        if let w = window { alert.beginSheetModal(for: w) } else { alert.runModal() }
    }
}

/// Refreshes Accessibility status while Capture settings are visible. Folder status comes from the watchers.
final class Access: ObservableObject {
    @Published var accessibility = AXIsProcessTrusted()
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func stop() { timer?.invalidate(); timer = nil }

    deinit { timer?.invalidate() }

    func refresh() {
        guard timer != nil, NSApp.isActive else { return }
        let ax = AXIsProcessTrusted()
        if ax != accessibility { accessibility = ax }
    }

    static func openFilesSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// MARK: - Pages

struct GeneralPage: View {
    @ObservedObject var model: Model
    @EnvironmentObject private var nav: AppNav
    @State private var openAtLogin = LoginItem.on
    @State private var loginNote: String?

    var body: some View {
        SettingsPage(page: .general) {
            SettingsCard(title: "Floating tile") {
                ToggleRow(icon: "eye.slash", tint: .indigo, title: "Hide tile until needed",
                          detail: "Shows up when you copy something or press \(model.bubbleShortcut.label).", isOn: $model.hideBubble)
                if model.hideBubble {
                    RowDivider()
                    SettingRow(icon: "keyboard", tint: .indigo, title: "Show or hide tile", detail: model.shortcutNote) { ShortcutBox(model: model) }
                }
                RowDivider()
                SettingRow(icon: "command", tint: .indigo, title: "Open your history", detail: "Anywhere, then type to search and press ↩ to paste.") {
                    Text(Shortcut.panel.label).font(.fact(12)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
                }
            }
            SettingsCard(title: "App") {
                UpdateRow(updater: Updater.shared)
                RowDivider()
                ToggleRow(icon: "power", tint: .green, title: "Open at login", detail: loginNote, isOn: $openAtLogin)
                RowDivider()
                SettingRow(icon: "wand.and.stars", tint: .indigo, title: "ClipBubble setup") {
                    Button("Run setup…") { nav.runSetup() }
                }
            }
            SettingsCard(title: "History", footer: "Clearing removes every saved item and image, here and on your linked devices. It can't be undone.") {
                SettingRow(icon: "trash", tint: .red, title: "Clear all history") {
                    Button("Clear…") {
                        Dialogs.confirm("Clear all clipboard history?",
                                        "This removes every saved item and image, here and on your linked devices. It can't be undone.",
                                        ok: "Clear") { model.clearHistory() }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Quit ClipBubble") { NSApp.terminate(nil) }.controlSize(.regular)
            }
        }
        .onChange(of: openAtLogin) { _, on in loginNote = LoginItem.set(on) }
    }
}

struct CapturePage: View {
    @ObservedObject var model: Model
    @EnvironmentObject private var nav: AppNav
    @StateObject private var access = Access()
    @State private var autoPaste = UserDefaults.standard.object(forKey: "autoPaste") as? Bool ?? true
    @State private var readPictures = PictureText.on

    var body: some View {
        SettingsPage(page: .capture) {
            SettingsCard(title: "Save to history", footer: "Turning one off stops saving it and hides what's already there, for your agents too.") {
                let kinds = Prefs.categories.filter { !["screenshots", "downloads"].contains($0.key) }
                ForEach(Array(kinds.enumerated()), id: \.element.key) { i, c in
                    if i > 0 { RowDivider() }
                    ToggleRow(icon: c.icon, tint: .blue, title: c.title, detail: c.detail, isOn: model.pref(c.key))
                }
            }
            SettingsCard(title: "Search") {
                ToggleRow(icon: "text.viewfinder", tint: .blue, title: "Find pictures by the text in them",
                          detail: "Reads screenshots and copied images on this Mac. Nothing is sent anywhere.", isOn: $readPictures)
            }
            SettingsCard(title: "Permissions",
                         footer: "macOS doesn't let apps change these themselves. Switching one on asks for access; if it was blocked, Fix opens the right page in System Settings.") {
                PermissionRow(icon: "arrow.down.circle", tint: .teal, title: "Recent downloads", folder: FolderWatcher.downloadsFolder,
                              note: "New files in your Downloads folder", ok: model.folderAccess[.downloads], isOn: model.pref("downloads"),
                              fix: Access.openFilesSettings) { EmptyView() }
                RowDivider()
                PermissionRow(icon: "return", tint: .orange, title: "Auto-paste", folder: nil, note: autoPasteNote,
                              ok: autoPaste ? access.accessibility : nil, isOn: $autoPaste, fix: Access.openAccessibilitySettings) { EmptyView() }
            }
        }
        .onReceive(nav.windowVisibility) { $0 ? access.start() : access.stop() }
        .onDisappear { access.stop() }
        .onChange(of: readPictures) { _, on in PictureText.set(on) }
        .onChange(of: autoPaste) { _, on in
            UserDefaults.standard.set(on, forKey: "autoPaste")
            if on && !AXIsProcessTrusted() {
                AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            access.refresh()
        }
    }

    /// macOS keeps a grant for each signature: an entry left by an older copy stays switched on but no longer counts.
    private var autoPasteNote: String {
        let what = "↩ pastes into the app you were in. Needs Accessibility access."
        guard autoPaste, access.accessibility == false else { return what }
        return what + " If ClipBubble is already switched on there, that's an older copy: select it, remove it with −, then switch Auto-paste off and on here."
    }
}

private extension Model {
    func pref(_ key: String) -> Binding<Bool> {
        Binding(get: { _ = self.prefsTick; return Prefs.on(key) }, set: { self.setPref(key, $0) })
    }
}

struct ScreenshotsPage: View {
    @ObservedObject var model: Model
    @EnvironmentObject private var nav: AppNav
    @State private var copyShots = UserDefaults.standard.bool(forKey: "copyScreenshots")
    @State private var polishCard = UserDefaults.standard.bool(forKey: "polishCard")
    @AppStorage(Screencapture.replacementKey) private var replaceThumbnail = true
    @State private var export1x = UserDefaults.standard.bool(forKey: "polish.export1x")
    @State private var polishFolder = UserDefaults.standard.string(forKey: "polish.folder") ?? ""
    @State private var startStyle = PolishPreset.all.first { $0.style == PolishPreset.last }?.name ?? ""
    private var customFolder: Bool { _ = model.prefsTick; return !(UserDefaults.standard.string(forKey: "screenshotFolder") ?? "").isEmpty }

    var body: some View {
        SettingsPage(page: .screenshots) {
            SettingsCard(title: "Screenshots") {
                PermissionRow(icon: "camera.viewfinder", tint: .pink, title: "Save every screenshot", folder: FolderWatcher.screenshotFolder,
                              note: customFolder ? "Folder you picked" : "From your macOS screenshot setting",
                              ok: model.folderAccess[.screenshots], isOn: model.pref("screenshots"), fix: Access.openFilesSettings) {
                    HStack(spacing: 12) {
                        Button("Change folder…", action: pickFolder)
                        if customFolder {
                            Button("Use macOS setting") {
                                UserDefaults.standard.removeObject(forKey: "screenshotFolder")
                                model.setPref("screenshots", true)
                            }
                        }
                    }
                    .buttonStyle(.link).font(.system(size: 11))
                }
                RowDivider()
                ToggleRow(icon: "doc.on.clipboard", tint: .pink, title: "Also copy new ones to the clipboard",
                          detail: "Ready to paste the moment you take one.", isOn: $copyShots)
            }
            SettingsCard(title: "Polish", footer: "Choose Redact to hide details on the original image. Polish applies your starting style and copies the result.") {
                ToggleRow(icon: "sparkles", tint: .purple, title: "Show screenshot actions",
                          detail: "Redact, polish or copy from a preview beside the tile.", isOn: $polishCard)
                RowDivider()
                ToggleRow(icon: "photo.on.rectangle", tint: .purple, title: "Replace macOS screenshot preview",
                          detail: "Turns off the floating thumbnail so ClipBubble’s preview appears right away.",
                          isOn: Binding(get: { replaceThumbnail }, set: setThumbnailReplacement))
                RowDivider()
                SettingRow(icon: "paintpalette", tint: .purple, title: "Starting style",
                           detail: "The editor remembers the last style you used, starting from this one.") {
                    Picker("", selection: $startStyle) {
                        if startStyle.isEmpty { Text("Last used").tag("") }
                        ForEach(PolishPreset.all) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden().fixedSize()
                }
                RowDivider()
                SettingRow(icon: "folder", tint: .blue, title: "Save polished copies",
                           detail: polishFolder.isEmpty ? "Next to the original" : (polishFolder as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 10) {
                        if !polishFolder.isEmpty { Button("Next to Original") { polishFolder = "" }.buttonStyle(.link) }
                        Button("Change…", action: pickPolishFolder).controlSize(.small)
                    }
                    .font(.system(size: 11))
                }
                RowDivider()
                ToggleRow(icon: "arrow.down.right.and.arrow.up.left", tint: .gray, title: "Export at 1×",
                          detail: "Halves the width and height of a Retina screenshot for a smaller file.", isOn: $export1x)
            }
            if model.showsScreenshotThumbnail {
                SettingsCard(footer: "macOS waits for the floating thumbnail to close before saving the screenshot. Preview replacement requires Save every screenshot and Show screenshot actions.") {
                    SettingRow(icon: "timer", tint: .yellow, title: "Screenshots arrive a few seconds late") {
                        HStack {
                            if Prefs.on("screenshots") && polishCard {
                                Button("Replace Preview") { setThumbnailReplacement(true) }
                            }
                            Button("Open Screenshot") { Screencapture.openApp() }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .onReceive(nav.windowVisibility) { visible in
            if visible { model.screenshotThumbnailChanged(false) }
        }
        .onChange(of: copyShots) { _, on in UserDefaults.standard.set(on, forKey: "copyScreenshots") }
        .onChange(of: polishCard) { _, on in
            UserDefaults.standard.set(on, forKey: "polishCard")
            model.screenshotThumbnailChanged(false)
        }
        .onChange(of: export1x) { _, on in UserDefaults.standard.set(on, forKey: "polish.export1x") }
        .onChange(of: polishFolder) { _, p in UserDefaults.standard.set(p, forKey: "polish.folder") }
        .onChange(of: startStyle) { _, name in
            if let p = PolishPreset.all.first(where: { $0.name == name }) { PolishPreset.last = p.style }
        }
    }

    private func setThumbnailReplacement(_ on: Bool) {
        replaceThumbnail = on
        model.screenshotThumbnailChanged(on)
    }

    private func pickPolishFolder() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.canCreateDirectories = true
        open.message = "Pick where polished copies are saved."
        Dialogs.open(open) { url in polishFolder = url.path }
    }

    private func pickFolder() {
        let open = NSOpenPanel()
        open.canChooseDirectories = true
        open.canChooseFiles = false
        open.directoryURL = FolderWatcher.screenshotFolder
        open.message = "Pick the folder ClipBubble should watch for screenshots."
        Dialogs.open(open) { url in
            UserDefaults.standard.set(url.path, forKey: "screenshotFolder")
            model.setPref("screenshots", true)
        }
    }
}

protocol ScreenshotThumbnailDefaults {
    func bool(forKey key: String) -> Bool
    func string(forKey key: String) -> String?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    func synchronize() -> Bool
}

extension UserDefaults: ScreenshotThumbnailDefaults {}

/// Temporarily replaces the floating thumbnail and records the exact value to restore after a quit or crash.
final class Screencapture {
    static let replacementKey = "replaceMacOSScreenshotThumbnail"
    private static let priorKey = "screenshotThumbnailPriorValue"
    private static let domain = "com.apple.screencapture" as CFString
    private static let key = "show-thumbnail" as CFString
    private enum Prior: String { case enabled, unset }
    private enum ReadError: Error { case syncFailed }

    private let defaults: ScreenshotThumbnailDefaults
    private let readThumbnail: () throws -> Bool?
    private let writeThumbnail: (Bool?) -> Bool
    private var wasSuppressed = false
    private(set) var showsThumbnail = true

    init(defaults: ScreenshotThumbnailDefaults, readThumbnail: @escaping () throws -> Bool?, writeThumbnail: @escaping (Bool?) -> Bool) {
        self.defaults = defaults
        self.readThumbnail = readThumbnail
        self.writeThumbnail = writeThumbnail
    }

    static func system() -> Screencapture {
        Screencapture(defaults: UserDefaults.standard, readThumbnail: {
            guard CFPreferencesAppSynchronize(domain) else { throw ReadError.syncFailed }
            return CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool
        }, writeThumbnail: { value in
            CFPreferencesSetAppValue(key, value.map { NSNumber(value: $0) }, domain)
            return CFPreferencesAppSynchronize(domain)
        })
    }

    func sync(saveScreenshots: Bool, applyRequested: Bool = false) {
        let active = saveScreenshots && defaults.bool(forKey: "polishCard") && defaults.bool(forKey: Self.replacementKey)
        update(active: active, applyRequested: applyRequested)
    }

    func restore() { update(active: false, applyRequested: false) }

    private func update(active: Bool, applyRequested: Bool) {
        let current: Bool?
        do { current = try readThumbnail() } catch { return }
        showsThumbnail = current ?? true
        var prior = defaults.string(forKey: Self.priorKey).flatMap(Prior.init(rawValue:))
        let reenabled = showsThumbnail && (prior != nil || wasSuppressed)
        wasSuppressed = active && !showsThumbnail
        if reenabled {
            defaults.removeObject(forKey: Self.priorKey)
            prior = nil
            // Honor a change in Screenshot Options until the user explicitly asks ClipBubble to replace it again.
            if !applyRequested {
                defaults.set(false, forKey: Self.replacementKey)
                return
            }
        }

        if active && showsThumbnail {
            let original: Prior = current == nil ? .unset : .enabled
            // Persist ownership before changing the other domain so a later launch can recover it.
            defaults.set(original.rawValue, forKey: Self.priorKey)
            guard defaults.synchronize() else { defaults.removeObject(forKey: Self.priorKey); return }
            if writeThumbnail(false) { showsThumbnail = false; wasSuppressed = true }
            else { defaults.removeObject(forKey: Self.priorKey) }
        } else if !active, let prior, writeThumbnail(prior == .enabled ? true : nil) {
            defaults.removeObject(forKey: Self.priorKey)
            showsThumbnail = true
        }
    }

    static func openApp() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }
}

struct DevicesPage: View {
    @ObservedObject var model: Model
    @ObservedObject private var health = LinkHealth.shared
    @EnvironmentObject private var nav: AppNav
    @ObservedObject private var pro = ProStore.shared
    @State private var advanced = false
    @State private var pairing: NearbyPairing?
    @State private var pairingTask: Task<Void, Never>?
    @State private var pairingError: String?
    @State private var qr: DirectQR?
    @State private var qrError: String?

    private struct NearbyPairing {
        let id = UUID()
        let peer: DiscoveredPeer
        var code: String?
    }

    private struct DirectQR {
        let id = UUID()
        let image: NSImage
        let peers: [DirectPeer]
        let expires = ProcessInfo.processInfo.systemUptime + 600
    }

    private var nearbyRows: [DiscoveredPeer] {
        let peers = model.nearbyDevices
        // Keep the code and Cancel button available if the advertisement goes away during pairing.
        guard let pairing, !peers.contains(where: { $0.id == pairing.peer.id }) else { return peers }
        return peers + [pairing.peer]
    }

    var body: some View {
        SettingsPage(page: .devices) {
            if !health.issues.isEmpty {
                SettingsCard(title: "Needs Attention") {
                    ForEach(health.issues) { issueRow($0) }
                }
            }
            SettingsCard(title: "Linked Devices") {
                if model.directPeers.isEmpty { note("No devices linked yet. Choose a nearby device or scan a QR code.").padding(.vertical, 6) }
                ForEach(model.directPeers) { peer in linkedRow(peer) }
                if !model.syncPaused, model.directPeers.contains(where: { !model.isDirectConnected($0) }) {
                    note("Devices sync when both are on the same Wi-Fi.").padding(.vertical, 4)
                }
                if !pro.isPro, !Tier.mayLinkAnother {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                        note("Free ClipBubble links one device. To link a different one, unlink this one first.")
                        Spacer(minLength: 8)
                        Button("ClipBubble Pro") { MainMenu.openPage(.pro) }.buttonStyle(.link).font(.system(size: 11.5))
                    }
                    .padding(.vertical, 4)
                }
                Divider().padding(.vertical, 5)
                Toggle("Pause sync", isOn: Binding(get: { model.syncPaused }, set: {
                    model.syncPaused = $0
                    SyncEngine.shared.setPaused($0)
                }))
                .toggleStyle(.switch).controlSize(.small).padding(.vertical, 4)
            }
            SettingsCard(title: "Nearby Devices") {
                if nearbyRows.isEmpty { note("Looking for nearby ClipBubble devices…").padding(.vertical, 6) }
                ForEach(nearbyRows) { peer in nearbyRow(peer) }
                if let pairingError { note(pairingError).padding(.vertical, 4) }
                Divider().padding(.vertical, 5)
                HStack(alignment: .center, spacing: 10) {
                    SettingIcon(symbol: "qrcode", tint: .blue)
                    note("Scan with your iPhone's Camera or ClipBubble app. Syncs when both are on the same Wi-Fi.")
                    Spacer(minLength: 8)
                    Button(qr == nil ? "Show QR Code…" : "Done") { qr == nil ? showQR() : hideQR() }
                        .controlSize(.small)
                }
                .padding(.vertical, 5)
                if let qr {
                    Image(nsImage: qr.image).interpolation(.none).resizable().frame(width: 184, height: 184)
                        .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Direct Sync pairing QR code")
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .task(id: qr.id) { await watchQR(qr) }
                }
                if let qrError { note(qrError).padding(.vertical, 4) }
            }
            SettingsCard {
                DisclosureGroup("Advanced — Connect via SSH", isExpanded: $advanced) {
                    if advanced { SyncSettings(model: model).padding(.top, 8) }
                }
                .padding(.vertical, 5)
            }
        }
        .onReceive(nav.windowVisibility) { visible in
            DirectRuntime.shared.setDevicesVisible(visible)
            if visible { model.refreshDirectPeers(); LinkHealth.shared.checkSSH() } else { stopPairing() }
        }
        .onDisappear {
            DirectRuntime.shared.setDevicesVisible(false)
            stopPairing()
        }
    }

    private func issueRow(_ issue: LinkIssue) -> some View {
        HStack(alignment: .top, spacing: 10) {
            SettingIcon(symbol: "exclamationmark.triangle.fill", tint: .orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title).font(.system(size: 13, weight: .medium))
                note(issue.detail)
            }
            Spacer(minLength: 8)
            Button(issue.fix == .devices && !issue.id.hasPrefix("link:") ? "Show QR Code…" : issue.button) {
                // Already on this page: go to the part of it that fixes the problem.
                if issue.fix != .devices { health.fix(issue) { _ in } }
                else if issue.id.hasPrefix("link:"), !issue.id.hasPrefix("link:" + DirectPeers.prefix) { advanced = true }
                else if qr == nil { showQR() }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 6)
    }

    private func linkedRow(_ peer: DirectPeer) -> some View {
        let alias = DirectPeers.alias(for: peer.id)
        let enabled = model.directHosts.contains(alias)
        let connected = model.isDirectConnected(peer)
        return HStack(spacing: 10) {
            deviceLabel(peer.name, os: peer.os)
            Spacer(minLength: 8)
            Circle().fill(connected ? Color.green : Color.gray).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            note(linkStatus(peer, connected: connected, enabled: enabled))
            if peer.os != "ios" {
                Toggle("Connect to \(peer.name)", isOn: Binding(get: { model.directHosts.contains(alias) },
                    set: { model.setDirectHost(peer, on: $0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            Button("Unlink") { model.unlinkDirect(peer) }.controlSize(.small)
                .accessibilityLabel("Unlink \(peer.name)")
        }
        .padding(.vertical, 6)
    }

    private func linkStatus(_ peer: DirectPeer, connected: Bool, enabled: Bool) -> String {
        if connected { return "Connected" }
        if model.syncPaused { return "Paused" }
        if peer.os == "ios" { return "Waiting for iPhone" }
        guard enabled else { return "Outbound off" }
        switch model.links[DirectPeers.alias(for: peer.id)] {
        case .none, .connecting?: return "Connecting…"
        case .hostKeyChanged?: return "Identity changed"
        case .needsKeyAuth?: return "Link again to connect"
        case .versionMismatch?: return "Update needed"
        default: return "Offline"
        }
    }

    private func nearbyRow(_ peer: DiscoveredPeer) -> some View {
        let attempt = pairing.flatMap { $0.peer.id == peer.id ? $0 : nil }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                deviceLabel(attempt?.peer.name ?? peer.name, os: attempt?.peer.os ?? peer.os)
                Spacer(minLength: 8)
                if let attempt {
                    if attempt.code == nil { ProgressView().controlSize(.small) }
                    Button("Cancel", action: cancelNearby).controlSize(.small)
                } else {
                    Button("Link") { pairNearby(peer) }.controlSize(.small).disabled(pairing != nil)
                        .accessibilityLabel("Link with \(peer.name)")
                }
            }
            if let attempt {
                Group {
                    if let code = attempt.code {
                        let formatted = Text(code).font(.system(.body, design: .monospaced).weight(.semibold))
                        Text("Confirm \(formatted) on \(attempt.peer.name)…")
                    } else {
                        note("Connecting to \(attempt.peer.name)…")
                    }
                }
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 6)
    }

    private func deviceLabel(_ name: String, os: String) -> some View {
        let kind = DirectDeviceKind(rawValue: os) ?? .macos
        return HStack(spacing: 10) {
            SettingIcon(symbol: kind.symbol, tint: .blue).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .medium))
                note(kind.name)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func pairNearby(_ peer: DiscoveredPeer) {
        guard Tier.mayLink(LinkedDevices.direct(peer.id)) else { return MainMenu.openPage(.pro) }
        let attempt = NearbyPairing(peer: peer)
        pairing = attempt
        pairingError = nil
        let engine = SyncEngine.shared
        pairingTask = Task { @MainActor in
            do {
                let identity = try DirectIdentity.shared(deviceId: engine.device)
                let linked = try await DirectPairingClient.pairNearby(endpoint: peer.endpoint,
                    expectedFPPrefix: peer.fingerprintPrefix, localIdentity: identity,
                    deviceId: engine.device, name: engine.name, os: Platform.os) { code in
                    if pairing?.id == attempt.id { pairing?.code = code }
                }
                guard pairing?.id == attempt.id, !Task.isCancelled else { return }
                guard linked.id == peer.id else { throw DirectPairError.invalidDevice }
                DirectPeers.save(linked)
                if linked.os == "ios" { model.refreshDirectPeers() }
                else { model.setDirectHost(linked, on: true) }
            } catch {
                guard pairing?.id == attempt.id, !Task.isCancelled else { return }
                pairingError = "Couldn't link with \(peer.name). \(error.localizedDescription)"
            }
            pairing = nil
            pairingTask = nil
        }
    }

    private func cancelNearby() {
        pairing = nil
        pairingTask?.cancel()
        pairingTask = nil
    }

    private func showQR() {
        qrError = nil
        let runtime = DirectRuntime.shared
        guard runtime.server?.port != nil else {
            qrError = "Direct Sync is unavailable. Try again when it is listening."
            return
        }
        let peers = DirectPeers.all
        guard let url = runtime.startQRPairing(), let image = PairingServer.qr(url) else {
            runtime.stopQRPairing()
            qrError = "Couldn't create a QR code. Check your network connection and try again."
            return
        }
        qr = DirectQR(image: image, peers: peers)
    }

    @MainActor private func watchQR(_ offer: DirectQR) async {
        while qr?.id == offer.id {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard qr?.id == offer.id, !Task.isCancelled else { return }
            model.refreshDirectPeers()
            if model.directPeers.contains(where: { !offer.peers.contains($0) }) {
                hideQR()
                return
            }
            if ProcessInfo.processInfo.systemUptime >= offer.expires {
                hideQR()
                qrError = "This QR code expired. Show a new code to link your iPhone."
                return
            }
        }
    }

    private func hideQR() {
        DirectRuntime.shared.stopQRPairing()
        qr = nil
    }

    private func stopPairing() {
        cancelNearby()
        hideQR()
        pairingError = nil
        qrError = nil
    }
}

struct AppearancePage: View {
    @ObservedObject var model: Model
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        SettingsPage(page: .appearance) {
            HStack(spacing: 12) {
                ForEach(ClipAppearance.allCases, id: \.self) { theme in
                    Button { look = theme } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 0) {
                                VStack(alignment: .leading, spacing: 5) {
                                    ClipMark(size: 18)
                                    JoinedRow(join: 4, radius: 3).fill(theme.page).frame(height: 12)
                                    Rectangle().fill(theme.quiet).frame(width: 20, height: 2)
                                }.padding(.leading, 7)
                                VStack(alignment: .leading, spacing: 5) {
                                    RoundedRectangle(cornerRadius: 1).fill(theme.text).frame(width: 32, height: 5)
                                    Rectangle().fill(theme.muted).frame(height: 2)
                                    Rectangle().fill(theme.muted).frame(width: 26, height: 2)
                                }
                                .padding(9).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                .background(theme.page, in: RoundedRectangle(cornerRadius: 5))
                                .padding(7).padding(.leading, -7)
                            }
                            .background(theme.frame, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.divider))
                            HStack {
                                Text(theme.rawValue).font(.label(13))
                                Spacer()
                                if look == theme { Image(systemName: "checkmark").foregroundStyle(look.tint) }
                            }
                        }
                        .padding(8)
                        .background(look.text.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(look == theme ? look.tint : look.line,
                                                                                  lineWidth: look == theme ? 1.5 : 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.rawValue)
                    .accessibilityAddTraits(look == theme ? .isSelected : [])
                }
            }
            SettingsCard(title: "Floating tile") {
                ToggleRow(icon: "rectangle.stack", title: "Preview on hover",
                          detail: "Show the last three items when the pointer rests on the tile.", isOn: $model.previewOnHover)
                RowDivider()
                ToggleRow(icon: "number", title: "Show new item count",
                          detail: "Clear the count when you open the panel or the preview.", isOn: $model.showCount)
            }
            SettingsCard(title: "Tile artwork") {
                HStack(spacing: 12) {
                    TileArtwork(mark: model.mascot).frame(width: PanelMetrics.tile, height: PanelMetrics.tile)
                        .background(K.frame, in: RoundedRectangle(cornerRadius: 11))
                    if model.mascots.count > 1 {
                        Picker("Design", selection: Binding(get: { model.mascot.id }, set: {
                            Mascots.setActive($0)
                            model.loadMascots()
                        })) {
                            ForEach(model.mascots) { mark in Text(mark.name).tag(mark.id) }
                        }
                        .labelsHidden().frame(maxWidth: 180)
                    } else {
                        Text("ClipBubble").font(.label(14))
                    }
                    Spacer()
                    Button("Choose image…", action: addMascot)
                }.padding(.vertical, 7)
            }
        }
    }

    private func addMascot() {
        let open = NSOpenPanel()
        open.allowedContentTypes = [.png, .gif, .jpeg, .svg, .heic, .webP]
        open.message = "Choose a square image for the floating tile. Transparent backgrounds work best."
        Dialogs.open(open) { url in
            do {
                let m = try Mascots.add(name: url.deletingPathExtension().lastPathComponent, kind: "image", states: ["idle": url.path])
                Mascots.setActive(m.id)
                model.loadMascots()
            } catch {
                Dialogs.show(error)
            }
        }
    }
}

struct AgentsPage: View {
    @State private var copied = false
    @State private var copies = 0
    private let command = Bundle.main.executablePath ?? "ClipBubble"
    private let args = ["--mcp"]

    private func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    var body: some View {
        SettingsPage(page: .agents) {
            SettingsCard(footer: "Paste it into Claude Code, Codex, Cursor or another agent, and it connects itself.") {
                SettingRow(icon: "sparkles", tint: .purple, title: "Connect an agent",
                           detail: "Agents can search your history, see your screenshots, copy items and change your tile artwork.") {
                    Button {
                        Board.writeText(MCP.setupPrompt(binary: command), transient: true)
                        copied = true
                        copies += 1
                        let copy = copies
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { if copies == copy { copied = false } }
                    } label: {
                        Label(copied ? "Copied" : "Copy setup prompt", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }
            }
            SettingsCard(title: "For your MCP config") {
                SettingRow(icon: "terminal", tint: .gray, title: "Command", detail: command) {
                    Button("Copy command") { Board.writeText(command, transient: true) }.controlSize(.small)
                }
                RowDivider()
                if let arguments = json(args) {
                    SettingRow(icon: "list.bullet", tint: .gray, title: "Args", detail: arguments) {
                        Button("Copy args") { Board.writeText(arguments, transient: true) }.controlSize(.small)
                    }
                }
                RowDivider()
                if let config = json(["mcpServers": ["clipbubble": ["command": command, "args": args]]]) {
                    SettingRow(icon: "curlybraces", tint: .gray, title: "Full JSON config") {
                        Button("Copy JSON") { Board.writeText(config, transient: true) }.controlSize(.small)
                    }
                }
            }
        }
    }
}

struct AboutPage: View {
    var body: some View {
        SettingsPage(page: .about) {
            PrintStrip(height: 122, caption: "KRNL   /   CLIPBUBBLE")
            SettingsCard {
                HStack(spacing: 16) {
                    ClipMark(size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ClipBubble").font(.label(19)).tracking(-0.55)
                        Text("Version \(Updater.current)").font(.fact(12)).foregroundStyle(.secondary)
                        Text("Your clipboard history on every computer and your iPhone, with no account and no cloud.")
                            .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 8)
            }
            SettingsCard {
                link("globe", .blue, "Website", "https://clipbubble.krnl.studio")
                RowDivider()
                link("iphone", .blue, "ClipBubble for iPhone", "https://clipbubble.krnl.studio")
                RowDivider()
                link("questionmark.circle", .blue, "Help and support", "https://clipbubble.krnl.studio/support")
                RowDivider()
                link("hand.raised", .blue, "Privacy policy", "https://clipbubble.krnl.studio/privacy")
            }
        }
    }

    private func link(_ icon: String, _ tint: Color, _ title: String, _ url: String) -> some View {
        SettingRow(icon: icon, tint: tint, title: title) {
            Link(destination: URL(string: url)!) { Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold)) }
        }
    }
}
