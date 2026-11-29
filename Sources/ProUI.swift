import AppKit
import SwiftUI

/// The iPhone app's Pro colors, so the upgrade looks the same on every device.
enum ProBrand {
    static let sky = Color(red: 0xA9 / 255, green: 0xD4 / 255, blue: 0xFF / 255)
    static let periwinkle = Color(red: 0xC4 / 255, green: 0xD3 / 255, blue: 0xFF / 255)
    static let lavender = Color(red: 0xD6 / 255, green: 0xC9 / 255, blue: 0xFF / 255)
    static let peach = Color(red: 0xFF / 255, green: 0xD8 / 255, blue: 0xC2 / 255)
    static let butter = Color(red: 0xFF / 255, green: 0xED / 255, blue: 0xB3 / 255)
    static let ink = Color(red: 0x17 / 255, green: 0x21 / 255, blue: 0x2E / 255)
    static let gradient = LinearGradient(colors: [sky, periwinkle, lavender], startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// Why the upgrade window opened, which sets what it leads with.
enum UpgradeReason { case history, devices, settings }

/// The upgrade window: one at a time, in front, from anywhere (the panel, the History page, Devices or a link).
final class Upgrade: NSObject, NSWindowDelegate {
    private static let shared = Upgrade()
    private var window: NSWindow?
    private let state = UpgradeState()

    static func show(_ reason: UpgradeReason) { shared.open(reason) }

    private func open(_ reason: UpgradeReason) {
        state.reason = reason
        let w = window ?? make()
        Presence.opened(w)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func make() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 640),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "ClipBubble Pro"
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.contentViewController = NSHostingController(rootView: UpgradeView(state: state, close: { [weak w] in w?.performClose(nil) }))
        w.setContentSize(NSSize(width: 460, height: 640))
        w.center()
        w.delegate = self
        window = w
        return w
    }

    func windowWillClose(_ n: Notification) {
        if let w = n.object as? NSWindow { Presence.closed(w) }
    }
}

final class UpgradeState: ObservableObject {
    @Published var reason: UpgradeReason = .settings
}

struct UpgradeView: View {
    @ObservedObject var state: UpgradeState
    @ObservedObject private var pro = ProStore.shared
    let close: () -> Void
    @State private var showKey = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    VStack(spacing: 10) {
                        feature("laptopcomputer.and.iphone", ProBrand.sky, "Every device you use",
                                "Link as many Macs, Windows PCs, Linux computers and iPhones as you like. Free links one.")
                        feature("clock.arrow.circlepath", ProBrand.lavender, "Your whole week",
                                "History and search show all 7 days ClipBubble keeps. Free shows the last 24 hours.")
                        feature("heart.fill", ProBrand.peach, "Pay once, keep it",
                                "No subscription and no account. One key works on up to \(ProConfig.activationsPerKey) of your computers.")
                    }
                    if state.reason == .devices && !pro.isPro {
                        Text("Or unlink the device you have in Devices, then link a different one for free.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 30).padding(.top, 44).padding(.bottom, 16)
            }
            actions
        }
        .frame(width: 460, height: 640)
        .background(alignment: .topTrailing) {
            Circle().fill(ProBrand.sky.opacity(0.45)).frame(width: 420).blur(radius: 90).offset(x: 150, y: -210)
                .accessibilityHidden(true)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: pro.pendingKey) { _, key in if !key.isEmpty { showKey = true } }
        .onAppear { if !pro.pendingKey.isEmpty { showKey = true } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            MascotView(mascot: Mascots.active(), hover: false, pressed: false, happy: pro.isPro, hoverTicks: 0, happyTicks: 0)
                .frame(width: 46, height: 46)
                .frame(width: 76, height: 76)
                .background(ProBrand.gradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: ProBrand.sky.opacity(0.5), radius: 14, y: 7)
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                Text("ClipBubble").font(.system(size: 30, weight: .heavy, design: .rounded))
                ProBadge()
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Text(pro.isPro ? "You have Pro. Thank you for supporting ClipBubble!" : headline)
                .font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var headline: String {
        switch state.reason {
        case .devices: return "Free ClipBubble links one device. Pro links all of them."
        case .history: return "Get back everything from the last 7 days, not just today."
        case .settings: return "Every device and your whole week, for one small price."
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if pro.isPro {
                Button(action: close) { Text("Done").frame(maxWidth: .infinity) }
                    .buttonStyle(ProButton())
                    .keyboardShortcut(.defaultAction)
            } else {
                Button { NSWorkspace.shared.open(ProConfig.checkout) } label: {
                    Text("Buy Pro — \(ProConfig.price)").frame(maxWidth: .infinity)
                }
                .buttonStyle(ProButton())
                .keyboardShortcut(.defaultAction)
                Text("One-time purchase. Your license key arrives by email.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if showKey {
                    LicenseKeyEntry(pro: pro)
                } else {
                    Button("Already bought it? Enter your license key") { showKey = true }
                        .buttonStyle(.link).font(.system(size: 12, weight: .medium))
                }
            }
            if let note = pro.note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 30).padding(.top, 14).padding(.bottom, 22)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.92))
        .overlay(alignment: .top) { Divider().opacity(0.5) }
    }

    private func feature(_ symbol: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(ProBrand.ink)
                .frame(width: 36, height: 36)
                .background(color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .semibold, design: .rounded))
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
        .accessibilityElement(children: .combine)
    }
}

/// The butter "PRO" capsule.
struct ProBadge: View {
    var small = false

    var body: some View {
        Text("PRO").font(.system(size: small ? 9.5 : 12, weight: .heavy, design: .rounded)).foregroundStyle(ProBrand.ink)
            .padding(.horizontal, small ? 6 : 8).padding(.vertical, small ? 2 : 3)
            .background(ProBrand.butter, in: Capsule())
    }
}

/// A big gradient button with the brand's ink text.
struct ProButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(ProBrand.ink)
            .padding(.vertical, 11)
            .background(ProBrand.gradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: ProBrand.sky.opacity(configuration.isPressed ? 0.2 : 0.55), radius: 10, y: 4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// The license key field and its Activate button.
struct LicenseKeyEntry: View {
    @ObservedObject var pro: ProStore

    var body: some View {
        HStack(spacing: 8) {
            TextField("License key", text: $pro.pendingKey)
                .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                .onSubmit(activate)
            Button(pro.busy ? "Activating…" : "Activate", action: activate)
                .disabled(pro.busy || LicenseAPI.clean(pro.pendingKey).isEmpty)
        }
        .controlSize(.regular)
    }

    private func activate() {
        guard !pro.busy else { return }
        pro.activate(pro.pendingKey)
    }
}

/// At the end of the history on free: how much more Pro would show.
struct LockedHistoryRow: View {
    let count: Int
    var compact = false
    @State private var hover = false

    var body: some View {
        Button { Upgrade.show(.history) } label: {
            HStack(spacing: compact ? 10 : 13) {
                Image(systemName: "lock.fill").font(.system(size: compact ? 11 : 14, weight: .semibold)).foregroundStyle(ProBrand.ink)
                    .frame(width: compact ? 26 : 34, height: compact ? 26 : 34)
                    .background(ProBrand.butter, in: RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(count == 1 ? "1 older item" : "\(count) older items") — Pro shows your whole week")
                        .font(.system(size: compact ? 12 : 13, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text("Free shows the last 24 hours. Nothing older is deleted.")
                        .font(.system(size: compact ? 10.5 : 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text("Unlock").font(.system(size: compact ? 11 : 12, weight: .bold, design: .rounded)).foregroundStyle(ProBrand.ink)
                    .padding(.horizontal, compact ? 10 : 12).padding(.vertical, compact ? 4 : 6)
                    .background(ProBrand.sky, in: Capsule())
            }
            .padding(compact ? 8 : 12)
            .background(RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous)
                .fill(compact ? Color.white.opacity(hover ? 0.1 : 0.05) : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous)
                .strokeBorder(compact ? Color.white.opacity(0.08) : Color(nsColor: .separatorColor).opacity(hover ? 1 : 0.6)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityHint("Opens ClipBubble Pro")
    }
}

// MARK: - Settings page

struct ProPage: View {
    @ObservedObject private var pro = ProStore.shared
    @State private var confirmDeactivate = false

    var body: some View {
        SettingsPage(page: .pro) {
            SettingsCard {
                HStack(spacing: 12) {
                    SettingIcon(symbol: "crown.fill", tint: .orange, size: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("ClipBubble Pro").font(.system(size: 14, weight: .semibold))
                            if pro.isPro { ProBadge(small: true) }
                        }
                        Text(statusLine).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Text(pro.statusText).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                .padding(.vertical, 8)
                if !pro.isPro {
                    RowDivider()
                    HStack(spacing: 10) {
                        Button { NSWorkspace.shared.open(ProConfig.checkout) } label: {
                            Text("Buy Pro — \(ProConfig.price)").padding(.horizontal, 18)
                        }
                        .buttonStyle(ProButton())
                        Button("What's included") { Upgrade.show(.settings) }.buttonStyle(.link).font(.system(size: 12))
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
            }
            SettingsCard(title: "License key",
                         footer: "One key works on \(ProConfig.activationsPerKey) computers. Deactivate it here to move it to another one. ClipBubble checks it once a day, and never turns Pro off just because you're offline.") {
                if let key = pro.record.key {
                    SettingRow(icon: "key.fill", tint: .blue, title: masked(key), detail: keyLine) {
                        HStack(spacing: 6) {
                            Button("Check again") { pro.recheck() }.disabled(pro.busy)
                            Button("Deactivate on this computer") { confirmDeactivate = true }.disabled(pro.busy)
                        }
                        .controlSize(.small)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pro.record.earlySupporter ? "You don't need one, but a key you bought works here too."
                             : "Bought Pro? Paste the key from your receipt email. It also restores Pro after a reinstall.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        LicenseKeyEntry(pro: pro)
                    }
                    .padding(.vertical, 8)
                }
                if let note = pro.note {
                    Text(note).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                }
            }
        }
        .alert("Deactivate Pro on this Mac?", isPresented: $confirmDeactivate) {
            Button("Deactivate", role: .destructive) { pro.deactivate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac goes back to free, and the key can be used on another computer.")
        }
    }

    private var statusLine: String {
        switch pro.status {
        case .free: return "Free shows the last 24 hours and links one device. Pro shows your whole week and links them all."
        case .pro: return "Your whole week of history and every device. Thank you!"
        case .earlySupporter: return "You used ClipBubble before Pro, so Pro is yours free, forever. Thank you!"
        }
    }

    private var keyLine: String {
        if pro.record.valid { return "Active on this computer." }
        return "This key was turned off, so this Mac is on free. Check again, or contact support if that's a mistake."
    }

    private func masked(_ key: String) -> String { key.count > 4 ? "License ••••" + key.suffix(4) : "License" }
}
