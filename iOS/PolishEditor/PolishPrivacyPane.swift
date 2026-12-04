import SwiftUI

struct PolishPrivacyPane: View {
    @ObservedObject var session: PolishSession
    let start: (PolishPrivacyAction) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var privacyNamespace

    private var motion: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    private var autoRedactionCount: Int {
        session.doc.marks.filter(\.auto).count
    }

    private var canAutoRedact: Bool {
        !session.sensitiveKinds.isEmpty || session.hideFaces
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    redactionStyleCard
                    autoRedactHeroCard
                    quickToolsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(PolishTheme.background.ignoresSafeArea())
            .navigationTitle("Privacy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        PolishHaptics.soft()
                        dismiss()
                    }
                    .fontWeight(.bold)
                    .frame(minHeight: 44)
                }
            }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
    }

    // MARK: Redaction Style Card

    private var redactionStyleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Redaction Style")
                    .font(.headline.weight(.bold))
                Spacer()
                Text(redactionSubtitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            HStack(spacing: 4) {
                ForEach(Mark.Redaction.allCases, id: \.self) { mode in
                    let selected = session.ink.redaction == mode
                    Button {
                        PolishHaptics.selection()
                        withAnimation(motion) {
                            session.setInk(mode, \.redaction, on: \.redaction, applyToSelection: false)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: redactionSymbol(mode))
                                .font(.caption.weight(.bold))
                            Text(mode.title)
                                .font(.subheadline.weight(.bold))
                        }
                        .foregroundStyle(selected ? PolishTheme.ink : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(PolishTheme.sky)
                                    .matchedGeometryEffect(id: "privacyStylePill", in: privacyNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PolishScaleButtonStyle(scale: 0.96))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(PolishTheme.wash, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .polishStudioCard()
    }

    private var redactionSubtitle: String {
        switch session.ink.redaction {
        case .pixelate: "Chunky mosaic blocks"
        case .blur: "Heavy Gaussian blur"
        case .solid: "Opaque solid bar"
        }
    }

    private func redactionSymbol(_ mode: Mark.Redaction) -> String {
        switch mode {
        case .pixelate: "square.grid.3x3"
        case .blur: "aqi.medium"
        case .solid: "square.fill"
        }
    }

    // MARK: Auto-Redact Hero Card

    private var autoRedactHeroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                PolishIconTile(symbol: "shield.lefthalf.filled", color: PolishTheme.sky, size: 42, filled: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-Redact")
                        .font(.headline.weight(.bold))
                    Text("Detect & cover private info on-device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if autoRedactionCount > 0 {
                    Text("\(autoRedactionCount) hidden")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(PolishTheme.ink)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(PolishTheme.mint, in: Capsule())
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 124), spacing: 8)], spacing: 8) {
                ForEach(Redactor.Kind.allCases, id: \.self) { kind in
                    let enabled = session.sensitiveKinds.contains(kind)
                    categoryPill(
                        title: shortTitle(for: kind),
                        accessibilityTitle: kind.title,
                        symbol: symbol(for: kind),
                        selected: enabled
                    ) {
                        PolishHaptics.selection()
                        withAnimation(motion) {
                            session.setSensitiveKind(kind, enabled: !enabled)
                        }
                    }
                }

                categoryPill(
                    title: "Faces",
                    accessibilityTitle: "Faces",
                    symbol: "face.smiling",
                    selected: session.hideFaces
                ) {
                    PolishHaptics.selection()
                    withAnimation(motion) {
                        session.hideFaces.toggle()
                    }
                }
            }

            VStack(spacing: 10) {
                Button {
                    PolishHaptics.medium()
                    dismiss()
                    start(.hide)
                } label: {
                    Label("Hide Sensitive Info", systemImage: "eye.slash.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PolishGlowButtonStyle())
                .disabled(!canAutoRedact)

                if autoRedactionCount > 0 {
                    Button(role: .destructive) {
                        PolishHaptics.warning()
                        withAnimation(motion) {
                            session.undoAutoRedactions()
                        }
                    } label: {
                        Label(
                            autoRedactionCount == 1
                                ? "Remove Auto Redaction"
                                : "Remove \(autoRedactionCount) Auto Redactions",
                            systemImage: "arrow.uturn.backward.circle.fill"
                        )
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(PolishTheme.danger)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(PolishTheme.danger.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(PolishScaleButtonStyle(scale: 0.97))
                    .accessibilityHint("Removes automatic redactions and keeps manual ones.")
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.top, 2)
        }
        .polishStudioCard()
    }

    private func categoryPill(title: String, accessibilityTitle: String, symbol: String, selected: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(selected ? PolishTheme.ink : .secondary)
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(selected ? PolishTheme.ink : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(selected ? PolishTheme.ink.opacity(0.85) : Color.secondary.opacity(0.45))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(
                selected ? PolishTheme.sky : PolishTheme.wash,
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(selected ? PolishTheme.tint.opacity(0.55) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.96))
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shortTitle(for kind: Redactor.Kind) -> String {
        switch kind {
        case .email: "Emails"
        case .phone: "Phones"
        case .card: "Cards"
        case .ip: "IP Addresses"
        case .secret: "Keys & Tokens"
        }
    }

    private func symbol(for kind: Redactor.Kind) -> String {
        switch kind {
        case .email: "envelope.fill"
        case .phone: "phone.fill"
        case .card: "creditcard.fill"
        case .ip: "network"
        case .secret: "key.fill"
        }
    }

    // MARK: Quick Action Cards

    private var quickToolsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Manual Tools & OCR")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            actionCard(
                title: "Draw Redaction",
                subtitle: "Drag a box over anything you want to hide",
                symbol: "rectangle.dashed",
                color: PolishTheme.peach
            ) {
                PolishHaptics.selection()
                session.use(.redact)
                dismiss()
            }

            actionCard(
                title: "Tap to Redact",
                subtitle: "Tap detected text, faces, or pictures to cover",
                symbol: "hand.point.up.left.and.text",
                color: PolishTheme.periwinkle
            ) {
                PolishHaptics.selection()
                session.use(.pick)
                dismiss()
            }

            actionCard(
                title: "Copy Visible Text (OCR)",
                subtitle: "Extract unredacted text straight to clipboard",
                symbol: "text.viewfinder",
                color: PolishTheme.mint
            ) {
                PolishHaptics.light()
                dismiss()
                start(.read)
            }
        }
    }

    private func actionCard(title: String, subtitle: String, symbol: String, color: Color,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                PolishIconTile(symbol: symbol, color: color, size: 40, filled: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .polishStudioCard(padding: 13, radius: 18)
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.98))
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
