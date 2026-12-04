import SwiftUI

struct PolishPrivacyPane: View {
    @ObservedObject var session: PolishSession
    let start: (PolishPrivacyAction) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Redact") {
                    Picker("Mode", selection: Binding(
                        get: { session.ink.redaction },
                        set: { session.setInk($0, \.redaction, on: \.redaction, applyToSelection: false) }
                    )) {
                        ForEach(Mark.Redaction.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    Button {
                        session.use(.redact)
                        dismiss()
                    } label: {
                        Label("Draw a Redaction", systemImage: "rectangle.dashed").frame(minHeight: 44)
                    }
                    Button {
                        session.use(.pick)
                        dismiss()
                    } label: {
                        Label("Tap to Redact", systemImage: "hand.point.up.left.and.text").frame(minHeight: 44)
                    }
                }

                Section("Hide Sensitive Info") {
                    ForEach(Redactor.Kind.allCases, id: \.self) { kind in
                        Toggle(kind.title, isOn: Binding(
                            get: { session.sensitiveKinds.contains(kind) },
                            set: { enabled in session.setSensitiveKind(kind, enabled: enabled) }
                        ))
                        .frame(minHeight: 44)
                    }
                    Toggle("Faces", isOn: $session.hideFaces).frame(minHeight: 44)
                    Button {
                        dismiss()
                        start(.hide)
                    } label: {
                        Label("Hide Sensitive Info", systemImage: "eye.slash").frame(minHeight: 44)
                    }
                    .disabled(session.sensitiveKinds.isEmpty && !session.hideFaces)
                    if session.doc.marks.contains(where: \.auto) {
                        Button("Undo All", role: .destructive) { session.undoAutoRedactions() }
                            .frame(minHeight: 44)
                            .accessibilityHint("Removes automatic redactions and keeps manual ones.")
                    }
                }

                Section {
                    Button {
                        dismiss()
                        start(.read)
                    } label: {
                        Label("Copy Text", systemImage: "text.viewfinder").frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle("Privacy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minHeight: 44)
                }
            }
        }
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
