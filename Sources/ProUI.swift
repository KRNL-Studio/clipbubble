import AppKit
import SwiftUI

struct LockedHistoryRow: View {
    let count: Int
    var compact = false
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed

    var body: some View {
        Button { MainMenu.openPage(.pro) } label: {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                Text(count == 1 ? "1 older clip" : "\(count) older clips")
                    .font(.read(compact ? 12 : 13))
                Spacer(minLength: 4)
                Text("7 days with Pro").font(.label(compact ? 12 : 13))
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            }
            .lineLimit(1)
            .foregroundStyle(look.muted)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: compact ? PanelMetrics.row : 40)
            .background(look.text.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens ClipBubble Pro settings")
    }
}

struct ProPage: View {
    @ObservedObject var pro = ProStore.shared
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed
    @State private var key = ""
    @State private var confirmDeactivate = false

    var body: some View {
        SettingsPage(page: .pro) {
            HStack(spacing: 14) {
                ClipBadge(size: 43)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pro.isPro ? "ClipBubble Pro" : "ClipBubble Free").font(.label(17))
                    Text(pro.isPro ? "7 days of history · Unlimited linked devices" : "24 hours of history · 1 linked device")
                        .font(.read(13)).foregroundStyle(look.muted)
                }
                Spacer()
                if pro.isPro {
                    Label("Active", systemImage: "checkmark.circle.fill").font(.label(13)).foregroundStyle(look.tint)
                }
            }
            if !pro.isPro {
                SettingsCard(title: "Desktop upgrade") {
                    HStack(alignment: .center, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Seven days of history on all your devices").font(.label(16))
                            Text("Link as many devices as you like. One key works on all your Mac, Windows and Linux computers. The iPhone app is free.")
                                .font(.read(13)).foregroundStyle(look.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Button { NSWorkspace.shared.open(ProConfig.checkout) } label: {
                            HStack(spacing: 6) {
                                Text("Buy Pro · \(ProConfig.price) once")
                                Image(systemName: "arrow.up.right")
                            }.fixedSize()
                        }
                        .buttonStyle(ClipButton(primary: true))
                        .accessibilityHint("Opens the ClipBubble website")
                    }.padding(.vertical, 12)
                }
            }
            SettingsCard(title: "License key", footer: "Dodo Payments checks your license online. Once activated, Pro keeps working offline.") {
                VStack(alignment: .leading, spacing: 10) {
                    if let saved = pro.record.key {
                        HStack(spacing: 9) {
                            Text(verbatim: "•••• " + String(saved.suffix(4))).font(.fact(13))
                            if !pro.record.valid { Text("Inactive").font(.label(12)).foregroundStyle(look.tint) }
                            Spacer()
                            Button("Check again") { pro.recheck() }
                            Button("Deactivate on this Mac") { confirmDeactivate = true }
                        }.disabled(pro.busy)
                    }
                    if !pro.record.licensed {
                        Text("Paste the key from your purchase email to activate or restore Pro on this Mac.")
                            .font(.read(13)).foregroundStyle(look.muted)
                        HStack(spacing: 10) {
                            SecureField("License key", text: $key)
                                .font(.fact(13)).textFieldStyle(.plain).padding(.horizontal, 10).frame(height: 34)
                                .background(look.text.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
                                .onSubmit(activate)
                            Button("Activate", action: activate)
                                .disabled(LicenseAPI.clean(key).isEmpty)
                        }.disabled(pro.busy)
                    }
                    if pro.busy {
                        ProgressView().controlSize(.small).accessibilityLabel("Checking license")
                    } else if let note = pro.note {
                        Text(note).font(.read(13)).foregroundStyle(look.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(.vertical, 10)
            }
        }
        .alert("Deactivate Pro on this Mac?", isPresented: $confirmDeactivate) {
            Button("Deactivate", role: .destructive) { pro.deactivate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your other devices will stay activated.")
        }
    }

    private func activate() {
        guard !pro.busy else { return }
        pro.activate(key) { if $0 { key = "" } }
    }
}
