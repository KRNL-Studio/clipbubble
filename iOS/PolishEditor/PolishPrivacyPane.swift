import SwiftUI

struct PolishPrivacyPane: View {
    @ObservedObject var session: PolishSession
    let start: (PolishPrivacyAction) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var automatic = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if session.doc.effectCount > 0 {
                        EffectNotice(count: session.doc.effectCount, replace: session.useInkForEffects)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        tool(.pick, "Tap to redact", "Choose a line, word, face or picture.")
                        Divider()
                        tool(.redact, "Draw a box", "Cover any area, even if the scan missed it.")
                        if session.doc.marks.contains(where: { $0.kind == .redact }) {
                            Divider()
                            tool(.select, "Adjust covers", "Move, resize or remove a cover.")
                        }
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Text("NEXT COVER").font(.fact()).tracking(0.6).foregroundStyle(Brand.muted)
                        CoverChoices(current: session.ink.redaction) { mode in
                            PolishHaptics.selection()
                            session.setInk(mode, \.redaction, on: \.redaction, applyToSelection: false)
                        }
                    }
                    Divider()
                    DisclosureGroup("Find sensitive details", isExpanded: $automatic) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Redactor.Kind.allCases, id: \.self) { kind in
                                Toggle(kind.title, isOn: Binding(
                                    get: { session.sensitiveKinds.contains(kind) },
                                    set: { session.setSensitiveKind(kind, enabled: $0) }
                                )).frame(minHeight: 44)
                            }
                            Toggle("Faces", isOn: $session.hideFaces).frame(minHeight: 44)
                            Text("Scans on this device. Review the result for missed details.")
                                .font(.read(14, relativeTo: .footnote)).foregroundStyle(Brand.muted)
                            Button { run(.hide) } label: {
                                Text("Find and hide").frame(maxWidth: .infinity)
                            }.buttonStyle(MobileButton()).disabled(session.sensitiveKinds.isEmpty && !session.hideFaces)
                            if session.doc.marks.contains(where: \.auto) {
                                Button("Remove automatic covers", role: .destructive, action: session.undoAutoRedactions)
                                    .frame(minHeight: 44)
                            }
                        }.font(.read(16)).padding(.top, 8)
                    }.font(.label(17))
                    Divider()
                    Button { run(.read) } label: {
                        Label("Copy visible text", systemImage: "text.viewfinder").frame(maxWidth: .infinity)
                    }.buttonStyle(MobileButton(primary: false))
                }
                .padding(.horizontal, 20).padding(.bottom, 22)
            }
            .background(Brand.background.ignoresSafeArea())
            .navigationTitle("Redact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.font(.label(16))
                }
            }
        }.tint(Brand.tint)
    }

    private func tool(_ tool: PolishTool, _ title: String, _ message: String) -> some View {
        Button {
            PolishHaptics.selection()
            session.use(tool)
            dismiss()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: tool == .redact ? "rectangle.dashed" : tool.symbol)
                    .font(.system(size: 18, weight: .medium)).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.label(17))
                    Text(message).font(.read(14, relativeTo: .subheadline))
                        .foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.system(size: 14))
            }
            .padding(.vertical, 13).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func run(_ action: PolishPrivacyAction) {
        dismiss()
        start(action)
    }
}

enum PolishPrivacyAction {
    case hide, read

    var progress: String {
        switch self {
        case .hide: "Finding sensitive information…"
        case .read: "Reading visible text…"
        }
    }
}
