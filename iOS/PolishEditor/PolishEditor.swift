import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Self-Contained Polish Theme & Haptics
// Compiled into both ClipBubble and ClipBubblePolish (which does not include Shared/Theme.swift).

enum PolishTheme {
    static let tint = dynamic(light: 0x2F7FD8, dark: 0x9CCBFF)
    static let sky = color(hex: 0xA9D4FF)
    static let periwinkle = color(hex: 0xC4D3FF)
    static let lavender = color(hex: 0xD6C9FF)
    static let mint = color(hex: 0xBDEBD6)
    static let peach = color(hex: 0xFFD8C2)
    static let butter = color(hex: 0xFFEDB3)
    static let rose = color(hex: 0xFFC9CE)
    static let cloud = color(hex: 0xE3E9F1)
    static let ink = color(hex: 0x17212E)
    static let bubble = color(hex: 0x8EC5FF)

    static let background = dynamic(light: 0xF4F7FB, dark: 0x0B0E13)
    static let canvas = dynamic(light: 0xEBF1F8, dark: 0x070A0E)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x161B23)
    static let wash = dynamic(light: 0xE9F0F8, dark: 0x212935)
    static let hairline = dynamic(light: 0xE2E9F1, dark: 0x262F3B)
    static let danger = dynamic(light: 0xD93848, dark: 0xFF6B78)
    static let success = dynamic(light: 0x1E9B63, dark: 0x5AD89B)

    static let uiBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark ? uiColor(hex: 0x0B0E13) : uiColor(hex: 0xF4F7FB)
    }

    static let gradient = LinearGradient(
        colors: [sky, periwinkle, lavender],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let cardRadius: CGFloat = 20

    static func color(hex: UInt32) -> Color { Color(uiColor: uiColor(hex: hex)) }

    static func uiColor(hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? uiColor(hex: dark) : uiColor(hex: light) })
    }
}

@MainActor
enum PolishHaptics {
    static func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.selectionChanged()
    }

    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func soft() {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

struct PolishGlowButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font((compact ? Font.subheadline : Font.body).weight(.bold))
            .fontDesign(.rounded)
            .foregroundStyle(PolishTheme.ink.opacity(isEnabled ? 1 : 0.45))
            .padding(.horizontal, compact ? 15 : 20)
            .padding(.vertical, compact ? 9 : 13)
            .background(PolishTheme.sky.opacity(isEnabled ? 1 : 0.45), in: Capsule())
            .shadow(
                color: PolishTheme.sky.opacity(isEnabled ? (configuration.isPressed ? 0.16 : 0.42) : 0),
                radius: compact ? 8 : 12,
                y: compact ? 3 : 5
            )
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.96 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct PolishScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
    }
}

struct PolishIconTile: View {
    let symbol: String
    var color: Color = PolishTheme.tint
    var size: CGFloat = 34
    var filled = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(filled ? PolishTheme.ink : color)
            .frame(width: size, height: size)
            .background(
                filled ? color : color.opacity(0.15),
                in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

extension View {
    func polishStudioCard(padding: CGFloat = 16, radius: CGFloat = PolishTheme.cardRadius) -> some View {
        self.padding(padding)
            .background(PolishTheme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(PolishTheme.hairline, lineWidth: 0.75)
            )
    }
}

// MARK: - Polish Editor Entry

struct PolishEditor: View {
    let url: URL
    let preferences: PolishPreferences
    var memoryLimited = false
    var onClose: (() -> Void)?
    var saveToHistory: ((Data) async -> Bool)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var session: PolishSession?
    @State private var failedToOpen = false

    var body: some View {
        ZStack {
            PolishTheme.background.ignoresSafeArea()
            if let session {
                PolishWorkspace(
                    session: session,
                    close: close,
                    memoryLimited: memoryLimited,
                    saveToHistory: saveToHistory
                )
                .transition(.opacity)
            } else if failedToOpen {
                VStack(spacing: 18) {
                    PolishIconTile(symbol: "photo.badge.exclamationmark", color: PolishTheme.rose, size: 56, filled: true)
                    VStack(spacing: 6) {
                        Text("Couldn’t Open Image")
                            .font(.title3.weight(.bold))
                        Text("This image may have been moved or is in an unsupported format.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button("Close", action: close)
                        .buttonStyle(PolishGlowButtonStyle())
                        .frame(minHeight: 44)
                }
                .padding(24)
                .frame(maxWidth: 320)
                .polishStudioCard()
                .padding(24)
                .transition(.opacity)
            } else {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(PolishTheme.tint)
                    Text("Opening Studio…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .polishStudioCard()
                .transition(.opacity)
            }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: session != nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: failedToOpen)
        .task(id: url) {
            let url = url, limit = memoryLimited ? 900 : 1600
            let input = await Task.detached(priority: .userInitiated) { PolishInput.load(url, maxSide: limit) }.value
            guard !Task.isCancelled else { return }
            if let input {
                session = PolishSession(input: input, preferences: preferences, memoryLimited: memoryLimited)
            } else {
                failedToOpen = true
            }
        }
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
}

// MARK: - Studio Workspace

private enum PolishExportDestination {
    case copy, photos, share, history
}

private let polishPaletteNames = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "White", "Black"]

private struct PolishWorkspace: View {
    private struct Toast: Equatable {
        enum Tone { case info, success, warning }
        let id = UUID()
        let symbol: String
        let message: String
        let tone: Tone
    }

    @ObservedObject var session: PolishSession
    let close: () -> Void
    let memoryLimited: Bool
    let saveToHistory: ((Data) async -> Bool)?

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dockNamespace
    @Namespace private var contextNamespace

    @State private var showingInspector = false
    @State private var showingStyle = false
    @State private var showingPrivacy = false
    @State private var showingExport = false
    @State private var privacyWork: PolishPrivacyAction?
    @State private var toast: Toast?
    @State private var textAfterInspector: Mark?
    @State private var discard = false
    @State private var working = false
    @State private var error: String?
    @State private var sharing: PolishShareFile?
    @State private var lastExportedDoc: PolishDoc?
    @State private var copiedPulse = false
    @State private var copiedPulseID = 0
    /// Chosen in the Export sheet, run once that sheet has gone, so a share sheet never presents over one that's
    /// still animating away (SwiftUI drops a sheet presented mid-dismissal).
    @State private var pendingExport: PolishExportDestination?

    private var isDirty: Bool {
        session.hasUnsavedEdits(exported: lastExportedDoc)
    }

    private var hasStyleApplied: Bool {
        !session.doc.style.isPlain
    }

    private var hasRedactions: Bool {
        session.doc.marks.contains { $0.kind == .redact }
    }

    private var hasContextualBar: Bool {
        guard !showingStyle else { return false }
        if session.tool == .select, session.selected != nil { return true }
        return session.tool == .crop || session.tool == .redact || session.tool == .pick
    }

    private var quickMotion: Animation? {
        reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.82)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .disabled(showingStyle)
                .opacity(showingStyle ? 0.45 : 1)
                .animation(quickMotion, value: showingStyle)

            canvasStage

            bottomDock
                .disabled(showingStyle)
                .opacity(showingStyle ? 0.45 : 1)
                .animation(quickMotion, value: showingStyle)
        }
        .background(PolishTheme.background.ignoresSafeArea())
        .disabled(working || privacyWork != nil)
        .interactiveDismissDisabled()
        .task(id: toast?.id) {
            guard toast != nil else { return }
            do { try await Task.sleep(for: .seconds(3.2)) } catch { return }
            withAnimation(quickMotion) { toast = nil }
        }
        .sheet(isPresented: $showingInspector, onDismiss: {
            if let mark = textAfterInspector {
                textAfterInspector = nil
                session.requestText(mark, existing: true)
            }
        }) {
            PolishInspector(session: session, editText: editSelectedText)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showingStyle) {
            PolishStylePane(session: session)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showingPrivacy) {
            PolishPrivacyPane(session: session, start: handlePrivacy)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showingExport, onDismiss: {
            guard let destination = pendingExport else { return }
            pendingExport = nil
            export(destination, closeAfter: destination != .share)
        }) {
            PolishExportSheet(
                dimensions: outputDimensions,
                canSaveToHistory: saveToHistory != nil,
                onSelect: { destination in
                    pendingExport = destination
                    showingExport = false
                }
            )
            .presentationDetents(exportDetents)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
        }
        .sheet(item: $sharing) { file in
            PolishShareSheet(file: file) { completed in
                // Only a finished share counts as exported; a cancelled one leaves the edits worth keeping.
                if completed {
                    lastExportedDoc = file.doc
                    PolishHaptics.success()
                }
            }
            .presentationDetents([.medium, .large])
            .ignoresSafeArea()
        }
        .confirmationDialog("Discard your edits?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard Edits", role: .destructive) {
                PolishHaptics.warning()
                close()
            }
            Button("Keep Editing", role: .cancel) {}
        }
        .sheet(isPresented: Binding(
            get: { session.textRequest != nil },
            set: { if !$0 { session.textRequest = nil } }
        )) {
            PolishTextComposer(session: session)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
        }
        .alert("Couldn’t Export Image", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    /// The Export sheet fits its rows exactly at standard sizes and grows with Dynamic Type instead of clipping.
    private var exportDetents: Set<PresentationDetent> {
        if typeSize > .large { return [.medium, .large] }
        return [.height(saveToHistory != nil ? 375 : 305), .medium]
    }

    // MARK: Top Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button(action: cancel) {
                if typeSize.isAccessibilitySize {
                    Image(systemName: "xmark")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(PolishTheme.wash, in: Circle())
                } else {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(PolishTheme.wash, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(PolishScaleButtonStyle())
            .accessibilityLabel(isDirty ? "Discard or Close" : "Close")

            Spacer(minLength: 4)

            // Centered Undo / Redo pill group
            HStack(spacing: 0) {
                Button {
                    PolishHaptics.light()
                    session.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .foregroundStyle(session.history.canUndo ? Color.primary : Color.secondary.opacity(0.35))
                .disabled(!session.history.canUndo)
                .accessibilityLabel("Undo")

                Rectangle()
                    .fill(PolishTheme.hairline)
                    .frame(width: 1, height: 18)

                Button {
                    PolishHaptics.light()
                    session.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .foregroundStyle(session.history.canRedo ? Color.primary : Color.secondary.opacity(0.35))
                .disabled(!session.history.canRedo)
                .accessibilityLabel("Redo")
            }
            .background(PolishTheme.card, in: Capsule())
            .overlay(Capsule().strokeBorder(PolishTheme.hairline, lineWidth: 0.75))
            .animation(quickMotion, value: session.history.canUndo)
            .animation(quickMotion, value: session.history.canRedo)

            Spacer(minLength: 4)

            // Fast One-Tap Copy
            Button {
                export(.copy, closeAfter: false)
            } label: {
                Image(systemName: copiedPulse ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(copiedPulse ? PolishTheme.success : PolishTheme.tint)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 36, height: 36)
                    .background(
                        (copiedPulse ? PolishTheme.success.opacity(0.16) : PolishTheme.wash),
                        in: Circle()
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PolishScaleButtonStyle())
            .accessibilityLabel("Copy Image")
            .accessibilityHint("Copies the polished image directly to your clipboard.")

            // Primary Export / Done pill
            Button {
                PolishHaptics.light()
                session.cancelInteraction?()
                showingExport = true
            } label: {
                if typeSize.isAccessibilitySize {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .frame(minWidth: 44, minHeight: 36)
                } else {
                    HStack(spacing: 5) {
                        Text("Export")
                            .lineLimit(1)
                            .fixedSize()
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12, weight: .bold))
                    }
                }
            }
            .buttonStyle(PolishGlowButtonStyle(compact: true))
            // The one action that must never truncate: the Spacers give way first on a compact width.
            .layoutPriority(1)
            .accessibilityLabel("Export")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(PolishTheme.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(PolishTheme.hairline).frame(height: 0.5)
        }
    }

    // MARK: Canvas Stage & Floating Overlays

    private var canvasStage: some View {
        GeometryReader { geometry in
            let styleBottomInset: CGFloat = showingStyle
                ? min(max(geometry.size.height * 0.48, 270), geometry.size.height * 0.55)
                : 0
            ZStack {
                PolishTheme.canvas

                PolishCanvas(
                    session: session,
                    acceptsInput: !working && privacyWork == nil && !showingPrivacy
                        && !showingInspector && !showingStyle && session.textRequest == nil
                        && sharing == nil && !showingExport && !discard && error == nil,
                    showsStylePreview: showingStyle,
                    bottomInset: styleBottomInset,
                    copy: { export(.copy, closeAfter: false) },
                    save: { export(saveToHistory == nil ? .photos : .history, closeAfter: true) },
                    close: cancel,
                    privacyAction: handlePrivacy
                )
            }
            .clipped()
            .overlay {
                if working || privacyWork != nil {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(PolishTheme.tint)
                        Text(privacyWork?.progress ?? "Preparing image…")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(PolishTheme.hairline, lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .overlay(alignment: .top) {
                if let banner = activeTopBanner {
                    bannerPill(banner)
                        .padding(.top, 12)
                        .padding(.horizontal, 16)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .top).combined(with: .opacity)
                        )
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if hasContextualBar {
                    contextualBar
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .bottom).combined(with: .opacity)
                        )
                }
            }
            .animation(quickMotion, value: toast?.id)
            .animation(quickMotion, value: tapHelp)
            .animation(quickMotion, value: hasContextualBar)
            .animation(quickMotion, value: session.selected?.id)
            .animation(quickMotion, value: session.tool)
            .animation(quickMotion, value: working || privacyWork != nil)
        }
    }

    private var activeTopBanner: Toast? {
        if let toast { return toast }
        if let help = tapHelp {
            let symbol = session.findingTapTargets
                ? "sparkle.magnifyingglass"
                : (session.tapScanFailed || session.tapTargets?.isEmpty == true ? "exclamationmark.triangle.fill" : "hand.point.up.left.fill")
            let tone: Toast.Tone = (session.tapScanFailed || session.tapTargets?.isEmpty == true) ? .warning : .info
            return Toast(symbol: symbol, message: help, tone: tone)
        }
        return nil
    }

    private func bannerPill(_ item: Toast) -> some View {
        let accent: Color = switch item.tone {
        case .info: PolishTheme.tint
        case .success: PolishTheme.success
        case .warning: Color.orange
        }
        return HStack(spacing: 8) {
            if session.findingTapTargets && toast == nil {
                ProgressView()
                    .controlSize(.mini)
                    .tint(PolishTheme.tint)
            } else {
                Image(systemName: item.symbol)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(accent)
            }
            Text(item.message)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: Capsule())
        .background(PolishTheme.card.opacity(0.68), in: Capsule())
        .overlay(Capsule().strokeBorder(PolishTheme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }

    // MARK: Contextual Floating Bar

    @ViewBuilder
    private var contextualBar: some View {
        if session.tool == .select, let mark = session.selected {
            selectedMarkBar(mark)
        } else if session.tool == .crop {
            cropBar
        } else if session.tool == .redact || session.tool == .pick {
            redactionModeBar(forSelection: false)
        }
    }

    /// The full bar when it fits; on a compact width (iPhone SE, mini, or a selected cover's three labeled styles on
    /// any iPhone) the labels fold into icons rather than pushing the capsule past the screen edge.
    private func selectedMarkBar(_ mark: Mark) -> some View {
        ViewThatFits(in: .horizontal) {
            selectedMarkBarContent(mark, compact: false)
            selectedMarkBarContent(mark, compact: true)
        }
    }

    private func selectedMarkBarContent(_ mark: Mark, compact: Bool) -> some View {
        let showsColors = mark.kind != .highlight && (mark.kind != .redact || mark.redaction == .solid)
        return HStack(spacing: 8) {
            if mark.kind == .redact {
                redactionModeSegments(forSelection: true, iconsOnly: compact)
            }

            if showsColors {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(Array(zip(RGBA.palette, polishPaletteNames)), id: \.0) { color, name in
                            quickColorDot(color, label: name, selected: mark.color == color) {
                                applyQuickColor(color, to: mark)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .frame(maxWidth: mark.kind == .text ? 175 : 220)
            }

            if mark.kind == .text {
                Button {
                    PolishHaptics.light()
                    session.requestText(mark, existing: true)
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .labelStyle(EditLabelStyle(iconOnly: compact))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(PolishTheme.ink)
                        .padding(.horizontal, compact ? 9 : 11)
                        .padding(.vertical, 7)
                        .background(PolishTheme.sky, in: Capsule())
                        .frame(minHeight: 34)
                }
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel("Edit Text")
            }

            if mark.kind != .highlight {
                Button {
                    PolishHaptics.light()
                    session.cancelInteraction?()
                    showingInspector = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(PolishTheme.wash, in: Circle())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel("More Options")
            }

            Rectangle()
                .fill(PolishTheme.hairline)
                .frame(width: 1, height: 20)

            Button(role: .destructive) {
                PolishHaptics.medium()
                session.deleteSelection()
            } label: {
                Image(systemName: "trash.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(PolishTheme.danger)
                    .frame(width: 34, height: 34)
                    .background(PolishTheme.danger.opacity(0.14), in: Circle())
            }
            .buttonStyle(PolishScaleButtonStyle())
            .accessibilityLabel("Delete Selected Mark")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .background(PolishTheme.card.opacity(0.76), in: Capsule())
        .overlay(Capsule().strokeBorder(PolishTheme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }

    private var cropBar: some View {
        let fitted = session.cropAspect.fit(in: session.sourceBounds)
        let current = session.doc.crop
        let isDefaultCrop = abs(current.minX - fitted.minX) < 1
            && abs(current.minY - fitted.minY) < 1
            && abs(current.width - fitted.width) < 1
            && abs(current.height - fitted.height) < 1

        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(PolishCropAspect.allCases) { aspect in
                        let selected = session.cropAspect == aspect
                        Button {
                            PolishHaptics.selection()
                            withAnimation(quickMotion) { session.setAspect(aspect) }
                        } label: {
                            Text(aspect.rawValue)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(selected ? PolishTheme.ink : .primary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background {
                                    if selected {
                                        Capsule()
                                            .fill(PolishTheme.sky)
                                            .matchedGeometryEffect(id: "cropAspectPill", in: contextNamespace)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(PolishScaleButtonStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            Rectangle()
                .fill(PolishTheme.hairline)
                .frame(width: 1, height: 20)

            Button {
                PolishHaptics.light()
                session.resetCrop()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isDefaultCrop ? Color.secondary.opacity(0.5) : PolishTheme.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(PolishTheme.wash.opacity(isDefaultCrop ? 0.5 : 1), in: Capsule())
            }
            .buttonStyle(PolishScaleButtonStyle())
            .disabled(isDefaultCrop)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .background(PolishTheme.card.opacity(0.76), in: Capsule())
        .overlay(Capsule().strokeBorder(PolishTheme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }

    private func redactionModeBar(forSelection: Bool) -> some View {
        redactionModeSegments(forSelection: forSelection)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .background(PolishTheme.card.opacity(0.76), in: Capsule())
            .overlay(Capsule().strokeBorder(PolishTheme.hairline, lineWidth: 0.75))
            .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }

    private struct EditLabelStyle: LabelStyle {
        let iconOnly: Bool
        func makeBody(configuration: Configuration) -> some View {
            if iconOnly { configuration.icon } else { HStack(spacing: 4) { configuration.icon; configuration.title } }
        }
    }

    private func redactionModeSegments(forSelection: Bool, iconsOnly: Bool = false) -> some View {
        let current = forSelection ? (session.selected?.redaction ?? session.ink.redaction) : session.ink.redaction
        return HStack(spacing: 4) {
            ForEach(Mark.Redaction.allCases, id: \.self) { mode in
                let selected = current == mode
                Button {
                    PolishHaptics.selection()
                    withAnimation(quickMotion) {
                        session.setInk(mode, \.redaction, on: \.redaction, applyToSelection: forSelection)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: redactionSymbol(mode))
                            .font((iconsOnly ? Font.caption : .caption2).weight(.bold))
                        if !iconsOnly {
                            Text(mode.title)
                                .font(.caption.weight(.bold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(selected ? PolishTheme.ink : .primary)
                    .padding(.horizontal, iconsOnly ? 11 : 10)
                    .frame(minHeight: 30)
                    .padding(.vertical, 7)
                    .background {
                        if selected {
                            Capsule()
                                .fill(PolishTheme.sky)
                                .matchedGeometryEffect(id: "redactModePill", in: contextNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func redactionSymbol(_ mode: Mark.Redaction) -> String {
        switch mode {
        case .pixelate: "square.grid.3x3"
        case .blur: "aqi.medium"
        case .solid: "square.fill"
        }
    }

    private func quickColorDot(_ color: RGBA, label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(Color(uiColor: color.ui))
                .frame(width: 24, height: 24)
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
                .overlay {
                    if selected {
                        Circle()
                            .strokeBorder(Color(uiColor: color.contrast.ui), lineWidth: 2)
                            .padding(2)
                    }
                }
                .frame(width: 30, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.88))
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func applyQuickColor(_ color: RGBA, to mark: Mark) {
        PolishHaptics.selection()
        if mark.kind == .redact {
            let before = session.doc
            var updated = mark
            updated.color = color
            session.replace(updated)
            session.commit(before)
        } else {
            session.setInk(color, \.color, on: \.color, commitChange: true)
        }
    }

    // MARK: Bottom Tool Dock

    private var bottomDock: some View {
        HStack(spacing: 6) {
            if typeSize.isAccessibilitySize {
                Menu {
                    ForEach(PolishTool.allCases) { tool in
                        Button {
                            PolishHaptics.selection()
                            session.use(tool)
                        } label: {
                            Label(tool.title, systemImage: session.tool == tool ? "checkmark" : tool.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: session.tool.symbol)
                            .font(.system(size: 20, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(session.tool.title)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 13, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(PolishTheme.ink)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(PolishTheme.sky, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .padding(.leading, 8)
                .accessibilityLabel("Tool, \(session.tool.title)")
            } else {
                toolStrip
            }

            Rectangle()
                .fill(PolishTheme.hairline)
                .frame(width: 1, height: 32)

            HStack(spacing: 2) {
                dockActionButton(
                    symbol: "slider.horizontal.3",
                    title: "Options",
                    activeDot: session.selected != nil
                ) {
                    PolishHaptics.light()
                    session.cancelInteraction?()
                    showingInspector = true
                }

                dockActionButton(
                    symbol: "paintpalette.fill",
                    title: "Style",
                    activeDot: hasStyleApplied
                ) {
                    PolishHaptics.light()
                    if session.tool == .crop { session.use(.select) }
                    session.cancelInteraction?()
                    showingStyle = true
                }

                dockActionButton(
                    symbol: "shield.lefthalf.filled",
                    title: "Privacy",
                    activeDot: hasRedactions
                ) {
                    PolishHaptics.light()
                    session.cancelInteraction?()
                    showingPrivacy = true
                }
            }
            .padding(.trailing, 8)
        }
        .padding(.vertical, 8)
        .background(PolishTheme.card)
        .overlay(alignment: .top) {
            Rectangle().fill(PolishTheme.hairline).frame(height: 0.75)
        }
    }

    private func dockActionButton(symbol: String, title: String, activeDot: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 26, height: 22)
                    if activeDot {
                        Circle()
                            .fill(PolishTheme.tint)
                            .frame(width: 6, height: 6)
                            .offset(x: 3, y: -1)
                    }
                }
                if !typeSize.isAccessibilitySize {
                    Text(title)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.primary)
            .frame(minWidth: 48, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(PolishScaleButtonStyle())
        .accessibilityLabel(title)
    }

    private var toolStrip: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(PolishTool.allCases) { tool in
                        let selected = session.tool == tool
                        Button {
                            if session.tool != tool {
                                PolishHaptics.selection()
                                withAnimation(quickMotion) { session.use(tool) }
                            } else {
                                PolishHaptics.soft()
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: tool.symbol)
                                    .font(.system(size: 17, weight: selected ? .bold : .medium))
                                    .frame(height: 20)
                                Text(tool.title)
                                    .font(.caption2.weight(selected ? .bold : .medium))
                                    .fixedSize()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(minWidth: 54, minHeight: 50)
                            .foregroundStyle(selected ? PolishTheme.ink : .primary)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                                        .fill(PolishTheme.sky)
                                        .matchedGeometryEffect(id: "activeToolPill", in: dockNamespace)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        }
                        .buttonStyle(PolishScaleButtonStyle(scale: 0.93))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(tool)
                    }
                }
                .padding(.horizontal, 10)
            }
            .onChange(of: session.tool) { _, tool in
                withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)) {
                    scroll.scrollTo(tool, anchor: .center)
                }
            }
        }
    }

    // MARK: Actions & Export

    private var outputDimensions: String {
        var doc = session.doc
        doc.marks = []
        doc = session.input.original(doc)
        let scale = PolishRenderer.exportScale(for: doc.style, retina: session.retina)
        let size = PolishLayout(doc: doc, scale: scale).canvas
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return "—" }
        return "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px"
    }

    private func cancel() {
        session.cancelInteraction?()
        if isDirty {
            PolishHaptics.light()
            discard = true
        } else {
            PolishHaptics.soft()
            close()
        }
    }

    private func editSelectedText() {
        textAfterInspector = session.selected
        showingInspector = false
    }

    private var tapHelp: String? {
        guard session.tool == .pick else { return nil }
        if session.findingTapTargets { return "Scanning text, faces, and pictures…" }
        if session.tapScanFailed { return "Couldn’t scan this image. Use Redact to draw a cover." }
        if session.tapTargets?.isEmpty == true { return "No targets found. Use Redact to draw a cover." }
        return "Tap to cover or uncover. Hold for a single word, or drag across items."
    }

    private func showToast(_ message: String, symbol: String, tone: Toast.Tone = .info) {
        withAnimation(quickMotion) {
            toast = Toast(symbol: symbol, message: message, tone: tone)
        }
        AccessibilityNotification.Announcement(message).post()
    }

    private func handlePrivacy(_ action: PolishPrivacyAction) {
        guard !working, privacyWork == nil else { return }
        if action == .hide, session.sensitiveKinds.isEmpty && !session.hideFaces {
            PolishHaptics.warning()
            showToast("Choose a category or Faces in Privacy.", symbol: "exclamationmark.circle.fill", tone: .warning)
            return
        }
        session.cancelInteraction?()
        if session.tool == .crop { session.use(.select) }
        let doc = session.input.original(session.doc)
        let kinds = session.sensitiveKinds, faces = session.hideFaces
        withAnimation(quickMotion) { toast = nil }
        privacyWork = action
        Task {
            defer { privacyWork = nil }
            do {
                switch action {
                case .hide:
                    let rectangles = try await session.vision.sensitive(kinds: kinds, faces: faces)
                    let replacedCovers = session.doc.marks.contains(where: \.auto)
                    let hidden = session.replaceAutoRedactions(rectangles)
                    if rectangles.isEmpty {
                        PolishHaptics.light()
                        let msg = replacedCovers ? "No matches. Previous auto-covers removed." : "No sensitive info found."
                        showToast(msg, symbol: "checkmark.shield.fill", tone: .info)
                    } else if hidden == 0 {
                        PolishHaptics.light()
                        showToast("No sensitive info in this crop.", symbol: "checkmark.shield.fill", tone: .info)
                    } else {
                        PolishHaptics.success()
                        let msg = hidden == 1 ? "Covered 1 sensitive item." : "Covered \(hidden) sensitive items."
                        showToast(msg, symbol: "eye.slash.fill", tone: .success)
                    }
                case .read:
                    let text = try await session.vision.text(in: doc)
                    if text.isEmpty {
                        PolishHaptics.light()
                        showToast("No visible text found.", symbol: "text.viewfinder", tone: .info)
                    } else {
                        UIPasteboard.general.string = text
                        PolishHaptics.success()
                        showToast("Visible text copied.", symbol: "doc.on.clipboard.fill", tone: .success)
                    }
                }
            } catch PolishVision.Failure.tooLarge {
                PolishHaptics.warning()
                showToast("Open in ClipBubble to scan at full size.", symbol: "exclamationmark.triangle.fill", tone: .warning)
            } catch {
                PolishHaptics.error()
                let msg = action == .hide ? "Couldn’t scan this image." : "Couldn’t read text in this image."
                showToast(msg, symbol: "exclamationmark.triangle.fill", tone: .warning)
            }
        }
    }

    private func export(_ destination: PolishExportDestination, closeAfter: Bool) {
        guard !working, privacyWork == nil else { return }
        session.cancelInteraction?()
        let exportedSnapshot = session.doc
        let doc = session.input.original(exportedSnapshot)
        let retina = session.retina
        let exportScale: CGFloat
        if memoryLimited {
            guard let fitted = PolishActionMemory.exportScale(for: doc, size: session.input.originalSize, retina: retina) else {
                PolishHaptics.error()
                error = "This image is too large to export from the share sheet. Choose a smaller output size or open it in ClipBubble."
                return
            }
            exportScale = fitted
        } else {
            exportScale = PolishRenderer.exportScale(for: doc.style, retina: retina)
        }
        working = true
        Task {
            defer { working = false }
            guard let png = await Task.detached(priority: .userInitiated, operation: {
                autoreleasepool { PolishRenderer.png(doc, scale: exportScale, reuseRedactions: false) }
            }).value else {
                PolishHaptics.error()
                error = memoryLimited ? "The shared image couldn’t be rendered." : "The source image may have been removed from ClipBubble."
                return
            }
            switch destination {
            case .copy:
                UIPasteboard.general.setData(png, forPasteboardType: UTType.png.identifier)
                lastExportedDoc = exportedSnapshot
                PolishHaptics.success()
                showToast("Copied to clipboard", symbol: "checkmark.circle.fill", tone: .success)
                if closeAfter {
                    try? await Task.sleep(for: .milliseconds(650))
                    close()
                } else {
                    copiedPulseID += 1
                    let pulse = copiedPulseID
                    withAnimation(quickMotion) { copiedPulse = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        // A newer copy restarts the checkmark instead of having it cut short.
                        guard pulse == copiedPulseID else { return }
                        withAnimation(quickMotion) { copiedPulse = false }
                    }
                }
            case .photos:
                let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard access == .authorized || access == .limited else {
                    PolishHaptics.error()
                    error = "Allow ClipBubble to add photos in Settings, then try again."
                    return
                }
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        let request = PHAssetCreationRequest.forAsset()
                        request.addResource(with: .photo, data: png, options: nil)
                    }
                    lastExportedDoc = exportedSnapshot
                    PolishHaptics.success()
                    showToast("Saved to Photos", symbol: "photo.badge.checkmark.fill", tone: .success)
                    if closeAfter {
                        try? await Task.sleep(for: .milliseconds(650))
                        close()
                    }
                } catch {
                    PolishHaptics.error()
                    self.error = "Photos couldn’t save this image. \(error.localizedDescription)"
                }
            case .share:
                do {
                    PolishHaptics.light()
                    sharing = try PolishShareFile(png: png, source: doc.source, doc: exportedSnapshot)
                } catch {
                    PolishHaptics.error()
                    self.error = "The image couldn’t be prepared for sharing."
                }
            case .history:
                if await saveToHistory?(png) == true {
                    lastExportedDoc = exportedSnapshot
                    PolishHaptics.success()
                    showToast("Saved to History", symbol: "checkmark.circle.fill", tone: .success)
                    if closeAfter {
                        try? await Task.sleep(for: .milliseconds(650))
                        close()
                    }
                } else {
                    PolishHaptics.error()
                    error = "ClipBubble couldn’t save a copy to history."
                }
            }
        }
    }
}

// MARK: - Sleek Export Sheet

private struct PolishExportSheet: View {
    let dimensions: String
    let canSaveToHistory: Bool
    let onSelect: (PolishExportDestination) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Label("Ready to Export", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(dimensions)
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(PolishTheme.ink)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(PolishTheme.sky, in: Capsule())
                    }
                    .padding(.horizontal, 4)

                    VStack(spacing: 10) {
                        exportRow(
                            title: "Copy Image",
                            subtitle: "Copy full-resolution PNG to clipboard",
                            symbol: "doc.on.doc.fill",
                            color: PolishTheme.sky,
                            filled: true
                        ) { onSelect(.copy) }

                        exportRow(
                            title: "Save to Photos",
                            subtitle: "Add polished image to Photo Library",
                            symbol: "photo.on.rectangle.angled",
                            color: PolishTheme.mint,
                            filled: true
                        ) { onSelect(.photos) }

                        exportRow(
                            title: "Share…",
                            subtitle: "AirDrop, Messages, Files & other apps",
                            symbol: "square.and.arrow.up",
                            color: PolishTheme.lavender,
                            filled: true
                        ) { onSelect(.share) }

                        if canSaveToHistory {
                            exportRow(
                                title: "Save to History",
                                subtitle: "Keep a polished copy in ClipBubble",
                                symbol: "clock.arrow.circlepath",
                                color: PolishTheme.peach,
                                filled: true
                            ) { onSelect(.history) }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(PolishTheme.background.ignoresSafeArea())
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .fontWeight(.semibold)
                        .frame(minHeight: 44)
                }
            }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
    }

    private func exportRow(title: String, subtitle: String, symbol: String, color: Color, filled: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                PolishIconTile(symbol: symbol, color: color, size: 40, filled: filled)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .polishStudioCard(padding: 13, radius: 18)
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.98))
    }
}

// MARK: - Text Entry Composer

private struct PolishTextComposer: View {
    @ObservedObject var session: PolishSession
    @FocusState private var isFocused: Bool
    /// The document before the first color or pill change to an existing note. Those changes preview live on the
    /// canvas; Apply keeps them as one undo step, Cancel (or swiping the sheet away) puts the note back.
    @State private var styleBefore: PolishDoc?
    @State private var resolved = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeColor: RGBA {
        session.textRequest?.mark.color ?? session.ink.color
    }

    private var activePill: Bool {
        session.textRequest?.mark.pill ?? session.ink.pill
    }

    private var isExisting: Bool {
        session.textRequest?.existing == true
    }

    private var isEmptyDraft: Bool {
        session.textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canApply: Bool {
        !isEmptyDraft || isExisting
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Text Input Card with live color / pill preview styling
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Annotation")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if activePill {
                                Text("Pill Badge")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color(uiColor: activeColor.contrast.ui))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(uiColor: activeColor.ui), in: Capsule())
                            }
                        }

                        TextField("Type your note…", text: $session.textDraft, axis: .vertical)
                            .font(.title3.weight(.semibold))
                            .lineLimit(3...7)
                            .focused($isFocused)
                            .padding(12)
                            .background(
                                activePill
                                    ? Color(uiColor: activeColor.ui).opacity(0.14)
                                    : PolishTheme.wash.opacity(0.7),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(
                                        isFocused ? PolishTheme.tint.opacity(0.55) : PolishTheme.hairline,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .polishStudioCard()

                    // Quick Color Swatches + Pill Toggle Card
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Style")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 38), spacing: 8)], spacing: 8) {
                            ForEach(Array(zip(RGBA.palette, polishPaletteNames)), id: \.0) { color, name in
                                Button {
                                    PolishHaptics.selection()
                                    updateColor(color)
                                } label: {
                                    Circle()
                                        .fill(Color(uiColor: color.ui))
                                        .frame(width: 34, height: 34)
                                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
                                        .overlay {
                                            if activeColor == color {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 14, weight: .bold))
                                                    .foregroundStyle(Color(uiColor: color.contrast.ui))
                                            }
                                        }
                                        .frame(width: 40, height: 40)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(PolishScaleButtonStyle(scale: 0.9))
                                .accessibilityLabel(name)
                                .accessibilityAddTraits(activeColor == color ? .isSelected : [])
                            }
                        }

                        Divider().overlay(PolishTheme.hairline)

                        Toggle(isOn: Binding(
                            get: { activePill },
                            set: { enabled in
                                PolishHaptics.selection()
                                updatePill(enabled)
                            }
                        )) {
                            HStack(spacing: 10) {
                                PolishIconTile(symbol: "capsule.fill", color: PolishTheme.sky, size: 30, filled: true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Pill Background")
                                        .font(.subheadline.weight(.semibold))
                                    Text("Wrap text in a solid rounded badge")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .tint(PolishTheme.tint)
                    }
                    .polishStudioCard()
                }
                .padding(16)
            }
            .background(PolishTheme.background.ignoresSafeArea())
            .navigationTitle(session.textRequest?.existing == true ? "Edit Text" : "Add Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        revertStyle()
                        session.textRequest = nil
                    }
                    .frame(minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isExisting && isEmptyDraft ? "Delete" : "Apply", role: isExisting && isEmptyDraft ? .destructive : nil) {
                        PolishHaptics.light()
                        resolved = true
                        if let styleBefore { session.commit(styleBefore) }
                        styleBefore = nil
                        session.applyText()
                    }
                    .fontWeight(.bold)
                    .frame(minHeight: 44)
                    .disabled(!canApply)
                }
            }
            .task {
                isFocused = true
                try? await Task.sleep(for: .milliseconds(80))
                if !Task.isCancelled { isFocused = true }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: activePill)
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
        .onDisappear(perform: revertStyle)
    }

    /// Puts an existing note's color and pill back as they were, without an undo step, unless Apply kept them.
    private func revertStyle() {
        guard !resolved else { return }
        resolved = true
        if let styleBefore, session.doc != styleBefore { session.doc = styleBefore }
        styleBefore = nil
    }

    private func updateColor(_ color: RGBA) {
        session.setInk(color, \.color, on: \.color, applyToSelection: false)
        guard let request = session.textRequest else { return }
        var mark = request.mark
        mark.color = color
        session.textRequest = PolishSession.TextRequest(mark: mark, existing: request.existing)
        if request.existing, var live = session.doc.marks.first(where: { $0.id == request.mark.id }) {
            if styleBefore == nil { styleBefore = session.doc }
            live.color = color
            session.replace(live)
        }
    }

    private func updatePill(_ pill: Bool) {
        session.setInk(pill, \.pill, on: \.pill, applyToSelection: false)
        guard let request = session.textRequest else { return }
        var mark = request.mark
        mark.pill = pill
        session.textRequest = PolishSession.TextRequest(mark: mark, existing: request.existing)
        if request.existing, var live = session.doc.marks.first(where: { $0.id == request.mark.id }) {
            if styleBefore == nil { styleBefore = session.doc }
            live.pill = pill
            session.replace(live)
        }
    }
}

// MARK: - Tool & Selection Inspector

private struct PolishInspector: View {
    @ObservedObject var session: PolishSession
    let editText: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showingColors = false
    @State private var sliderStart: PolishDoc?
    @State private var colorStart: PolishDoc?

    private var kind: Mark.Kind? { session.tool == .select ? session.selected?.kind : session.tool.mark }
    /// The selected cover's style, or the one the Redact tool will draw next.
    private var activeRedaction: Mark.Redaction { session.selected?.redaction ?? session.ink.redaction }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if session.tool == .crop {
                        cropCard
                    } else if session.tool == .pick {
                        redactionCard
                    } else if let kind {
                        if kind != .highlight && (kind != .redact || activeRedaction == .solid) {
                            paletteCard
                        }
                        parameters(kind)
                        if session.tool == .select {
                            selectionActionsCard(kind)
                        }
                    } else {
                        VStack(spacing: 10) {
                            PolishIconTile(symbol: "cursorarrow.click.2", color: PolishTheme.sky, size: 44, filled: true)
                            Text("Tap a mark on the canvas to edit it.")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .polishStudioCard(padding: 24)
                    }
                }
                .padding(16)
            }
            .background(PolishTheme.background.ignoresSafeArea())
            .navigationTitle(session.tool == .select ? "Selection" : session.tool.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.bold)
                        .frame(minHeight: 44)
                }
            }
            .sheet(isPresented: $showingColors, onDismiss: {
                if let colorStart { session.commit(colorStart) }
                colorStart = nil
            }) {
                PolishColorPicker(color: Binding(
                    get: { session.selected?.color ?? session.ink.color },
                    set: { applyColor($0, commit: colorStart == nil) }
                )) { showingColors = false }
            }
            .onDisappear { finishSlider() }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
    }

    private var cropCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Aspect Ratio")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                ForEach(PolishCropAspect.allCases) { aspect in
                    let selected = session.cropAspect == aspect
                    Button {
                        PolishHaptics.selection()
                        session.setAspect(aspect)
                    } label: {
                        Text(aspect.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selected ? PolishTheme.ink : .primary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(
                                selected ? PolishTheme.sky : PolishTheme.wash,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(PolishScaleButtonStyle())
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Button {
                PolishHaptics.light()
                session.resetCrop()
            } label: {
                Label("Reset Crop", systemImage: "arrow.counterclockwise")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(PolishTheme.wash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PolishScaleButtonStyle())
        }
        .polishStudioCard()
    }

    private var redactionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Redaction Style")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            Picker("Mode", selection: ink(\.redaction, mark: \.redaction)) {
                ForEach(Mark.Redaction.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.segmented)
        }
        .polishStudioCard()
    }

    private var paletteCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Color")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 8)], spacing: 8) {
                ForEach(Array(zip(RGBA.palette, polishPaletteNames)), id: \.0) { color, name in
                    swatch(color, label: name)
                }
                Button {
                    PolishHaptics.light()
                    colorStart = session.doc
                    showingColors = true
                } label: {
                    Image(systemName: "eyedropper.halffull")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(PolishTheme.wash, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel("Custom Color")
            }
        }
        .polishStudioCard()
    }

    @ViewBuilder private func parameters(_ kind: Mark.Kind) -> some View {
        if kind == .redact {
            redactionCard
        } else if kind == .highlight {
            if session.tool == .highlight {
                HStack(spacing: 12) {
                    PolishIconTile(symbol: "light.max", color: PolishTheme.butter, size: 36, filled: true)
                    Text("Drag around an area on the screenshot to spotlight it.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .polishStudioCard()
            }
        } else {
            markAppearanceCard(kind)
        }
    }

    private func markAppearanceCard(_ kind: Mark.Kind) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Appearance")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)

            if kind == .text || kind == .step {
                slider("Size", dimension(\.size, mark: \.size), range: 4...240, suffix: "pt")
            } else if kind != .measure || session.tool == .select {
                slider("Stroke Width", dimension(\.width, mark: \.width), range: 1...32, suffix: "pt")
            }

            if kind == .rect || kind == .ellipse {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fill")
                        .font(.subheadline.weight(.semibold))
                    Picker("Fill", selection: ink(\.fill, mark: \.fill)) {
                        Text("Outline").tag(Mark.Fill.stroke)
                        Text("Tinted").tag(Mark.Fill.both)
                        Text("Filled").tag(Mark.Fill.fill)
                    }
                    .pickerStyle(.segmented)
                }
            }
            if kind == .arrow {
                Toggle("Double Head", isOn: ink(\.doubleHead, mark: \.doubleHead))
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 40)
            }
            if kind == .text {
                Toggle("Pill Background", isOn: ink(\.pill, mark: \.pill))
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 40)
            }
        }
        .polishStudioCard()
    }

    private func selectionActionsCard(_ kind: Mark.Kind) -> some View {
        VStack(spacing: 10) {
            if kind == .text {
                Button {
                    PolishHaptics.light()
                    editText()
                } label: {
                    Label("Edit Text", systemImage: "pencil")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PolishGlowButtonStyle())
            }
            Button(role: .destructive) {
                PolishHaptics.medium()
                session.deleteSelection()
                dismiss()
            } label: {
                Label("Delete Mark", systemImage: "trash.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(PolishTheme.danger)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(PolishTheme.danger.opacity(0.12), in: Capsule())
            }
            .buttonStyle(PolishScaleButtonStyle())
        }
        .polishStudioCard()
    }

    private func swatch(_ color: RGBA, label: String) -> some View {
        let current = session.selected?.color ?? session.ink.color
        return Button {
            PolishHaptics.selection()
            applyColor(color, commit: true)
        } label: {
            Circle()
                .fill(Color(uiColor: color.ui))
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75))
                .overlay {
                    if current == color {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color(uiColor: color.contrast.ui))
                    }
                }
                .frame(width: 34, height: 34)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.9))
        .accessibilityLabel(label)
        .accessibilityAddTraits(current == color ? .isSelected : [])
    }

    private func slider(_ title: String, _ binding: Binding<CGFloat>, range: ClosedRange<CGFloat>, suffix: String) -> some View {
        let formatted = "\(Int(binding.wrappedValue.rounded())) \(suffix)"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(formatted)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(PolishTheme.wash, in: Capsule())
            }
            Slider(value: binding, in: range, step: 1) { Text(title) } onEditingChanged: { editing in
                if editing {
                    sliderStart = session.doc
                } else {
                    finishSlider()
                }
            }
            .frame(minHeight: 36)
        }
    }

    private func finishSlider() {
        if let sliderStart { session.commit(sliderStart) }
        sliderStart = nil
    }

    private func applyColor(_ color: RGBA, commit: Bool) {
        if var mark = session.selected, mark.kind == .redact {
            let before = session.doc
            mark.color = color
            session.replace(mark)
            if commit { session.commit(before) }
        } else {
            session.setInk(color, \.color, on: \.color, commitChange: commit)
        }
    }

    private func ink<T>(_ key: WritableKeyPath<PolishInk, T>, mark: WritableKeyPath<Mark, T>) -> Binding<T> {
        Binding(get: { session.selected?[keyPath: mark] ?? session.ink[keyPath: key] },
                set: { session.setInk($0, key, on: mark) })
    }

    private func dimension(_ key: WritableKeyPath<PolishInk, CGFloat>,
                           mark: WritableKeyPath<Mark, CGFloat>) -> Binding<CGFloat> {
        let unit = session.inkUnit
        return Binding(get: { session.selected.map { $0[keyPath: mark] / unit } ?? session.ink[keyPath: key] },
                       set: { session.setInk($0, key, on: mark, markValue: $0 * unit, commitChange: sliderStart == nil) })
    }
}

// MARK: - Color Picker & Share Helpers

struct PolishColorPicker: UIViewControllerRepresentable {
    @Binding var color: RGBA
    let done: () -> Void

    init(color: Binding<RGBA>, done: @escaping () -> Void) {
        _color = color
        self.done = done
    }

    func makeUIViewController(context: Context) -> UIColorPickerViewController {
        let view = UIColorPickerViewController()
        view.selectedColor = color.ui
        view.supportsAlpha = true
        view.delegate = context.coordinator
        return view
    }

    func updateUIViewController(_ view: UIColorPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIColorPickerViewControllerDelegate {
        var parent: PolishColorPicker
        init(_ parent: PolishColorPicker) { self.parent = parent }

        func colorPickerViewController(_ view: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) {
            parent.color = RGBA(color)
        }

        func colorPickerViewControllerDidFinish(_ view: UIColorPickerViewController) { parent.done() }
    }
}

private final class PolishShareFile: Identifiable {
    let url: URL
    /// The document this file was rendered from, marked exported once the share completes.
    let doc: PolishDoc

    init(png: Data, source: URL, doc: PolishDoc) throws {
        self.doc = doc
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let base = source.deletingPathExtension().lastPathComponent
        let name = PolishRenderer.polishedFilename(base: UUID(uuidString: base) == nil ? base : "Screenshot")
        url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct PolishShareSheet: UIViewControllerRepresentable {
    let file: PolishShareFile
    var completion: (Bool) -> Void = { _ in }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            DispatchQueue.main.async { completion(completed) }
        }
        return controller
    }

    func updateUIViewController(_ view: UIActivityViewController, context: Context) {}
}
