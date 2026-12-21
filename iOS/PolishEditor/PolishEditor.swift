import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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

struct PolishPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    func polishStudioCard(padding: CGFloat = 16, radius: CGFloat = Brand.radius) -> some View {
        brandCard(padding: padding, radius: radius)
    }
}

// MARK: - Polish Editor Entry

struct PolishEditor: View {
    let url: URL
    let preferences: PolishPreferences
    var memoryLimited = false
    var redactOnOpen = false
    var onClose: (() -> Void)?
    var saveToHistory: ((Data) async -> Bool)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var session: PolishSession?
    @State private var failedToOpen = false

    var body: some View {
        ZStack {
            Brand.background.ignoresSafeArea()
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
                    IconTile(symbol: "photo.badge.exclamationmark", color: K.scarlet, size: 56, filled: true)
                    VStack(spacing: 6) {
                        Text("Couldn’t Open Image")
                            .font(.title3.weight(.bold))
                        Text("This image may have been moved or is in an unsupported format.")
                            .font(.subheadline)
                            .foregroundStyle(Brand.muted)
                            .multilineTextAlignment(.center)
                    }
                    Button("Close", action: close)
                        .buttonStyle(MobileButton())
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
                        .tint(Brand.tint)
                    Text("Opening image…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Brand.muted)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .polishStudioCard()
                .transition(.opacity)
            }
        }

        .tint(Brand.tint)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: session != nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: failedToOpen)
        .task(id: url) {
            let url = url, limit = memoryLimited ? 900 : 1600
            let input = await Task.detached(priority: .userInitiated) { PolishInput.load(url, maxSide: limit) }.value
            guard !Task.isCancelled else { return }
            if let input {
                session = PolishSession(input: input, preferences: preferences, memoryLimited: memoryLimited, redactOnOpen: redactOnOpen)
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

/// The colors a kind of mark is offered, with their names.
private func polishPalette(_ kind: Mark.Kind?) -> [(RGBA, String)] {
    kind == .marker
        ? Array(zip(Mark.markerColors, ["Yellow", "Green", "Pink", "Blue", "Orange", "Purple"]))
        : Array(zip(RGBA.palette, ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "White", "Black"]))
}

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
    // Lock edits until dismissal, but remove the progress indicator before confirming success.
    private enum ExportPhase { case idle, preparing, complete }
    @State private var exportPhase: ExportPhase = .idle
    private var working: Bool { exportPhase != .idle }
    private var showingProgress: Bool { exportPhase == .preparing || privacyWork != nil }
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
        return session.tool == .crop
    }

    private var quickMotion: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.18)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !showingStyle {
                toolbar
                if session.doc.effectCount > 0 {
                    Button {
                        session.cancelInteraction?()
                        showingPrivacy = true
                    } label: {
                        Label("Blur and pixels may show details. Review", systemImage: "exclamationmark.triangle")
                            .font(.label(13, relativeTo: .footnote)).foregroundStyle(Brand.tint)
                            .frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal, 12)
                    }.buttonStyle(.plain)
                    .overlay(alignment: .bottom) { Divider() }
                } else if let guidance = tapHelp {
                    HStack(spacing: 7) {
                        if session.tool == .pick && session.findingTapTargets {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: session.tool == .pick && (session.tapScanFailed || session.tapTargets?.isEmpty == true)
                                  ? "exclamationmark.triangle" : session.tool == .redact ? "rectangle.dashed" : "hand.tap").foregroundStyle(Brand.tint)
                        }
                        Text(guidance).font(.read(13, relativeTo: .footnote))
                            .foregroundStyle(Brand.text).lineLimit(2).minimumScaleFactor(0.87)
                    }.padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Brand.background)
                    .overlay(alignment: .bottom) { Divider() }
                }
            }
            canvasStage
            if !showingStyle {
                if session.tool == .redact || session.tool == .pick {
                    redactionModeBar
                }
                bottomDock
            }
        }
        .background(Brand.background.ignoresSafeArea())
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
                .presentationCornerRadius(18)
        }
        .sheet(isPresented: $showingStyle) {
            PolishStylePane(session: session)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationCornerRadius(18)
        }
        .sheet(isPresented: $showingPrivacy) {
            PolishPrivacyPane(session: session, start: handlePrivacy)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationCornerRadius(18)
        }
        .sheet(isPresented: $showingExport, onDismiss: {
            guard let destination = pendingExport else { return }
            pendingExport = nil
            // Keep the edited preview in view when the original is still the active history item.
            let closeAfter = destination == .history || (destination != .share && (!hasRedactions || memoryLimited))
            export(destination, closeAfter: closeAfter)
        }) {
            PolishExportSheet(
                session: session, dimensions: outputDimensions,
                canSaveToHistory: saveToHistory != nil,
                onSelect: { destination in
                    pendingExport = destination
                    showingExport = false
                }
            )
            .presentationDetents(exportDetents)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(18)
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
                .presentationCornerRadius(18)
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
        if typeSize > .large || session.doc.effectCount > 0 { return [.medium, .large] }
        return [.height(saveToHistory != nil ? 375 : 305), .medium]
    }

    // MARK: Top Toolbar

    private var toolbar: some View {
        HStack(spacing: 4) {
            toolAction("xmark", isDirty ? "Discard or close" : "Close", cancel)
            Spacer(minLength: 1)
            toolAction("arrow.uturn.backward", "Undo", session.undo).disabled(!session.history.canUndo)
            toolAction("arrow.uturn.forward", "Redo", session.redo).disabled(!session.history.canRedo)
            Spacer(minLength: 1)
            toolAction(copiedPulse ? "checkmark" : "doc.on.doc", "Copy image") {
                export(.copy, closeAfter: false)
            }
            Button {
                PolishHaptics.light()
                session.cancelInteraction?()
                showingExport = true
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Export", systemImage: "square.and.arrow.up").fixedSize()
                    Image(systemName: "square.and.arrow.up").frame(minWidth: 22)
                }
            }
            .buttonStyle(MobileButton(compact: true))
            .accessibilityLabel("Export")
        }
        .padding(.leading, 4).padding(.trailing, 12).padding(.vertical, 6)
        .background(K.frame.ignoresSafeArea(edges: .top))
        .environment(\.colorScheme, .dark)
    }

    private func toolAction(_ symbol: String, _ name: String, _ action: @escaping () -> Void) -> some View {
        Button {
            PolishHaptics.light()
            action()
        } label: {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(name)
    }

    // MARK: Canvas Stage & Floating Overlays

    private var canvasStage: some View {
        GeometryReader { geometry in
            let styleBottomInset: CGFloat = showingStyle
                ? geometry.size.height / 2 + 36
                : 0
            ZStack {
                Brand.canvas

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
                if showingProgress {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(Brand.tint)
                        Text(privacyWork?.progress ?? "Preparing image…")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Brand.hairline, lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .overlay(alignment: .top) {
                if let banner = toast {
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
            .animation(quickMotion, value: showingProgress)
        }
    }

    private func bannerPill(_ item: Toast) -> some View {
        let accent: Color = switch item.tone {
        case .info: Brand.tint
        case .success: Brand.success
        case .warning: Color.orange
        }
        return HStack(spacing: 8) {
            Image(systemName: item.symbol).font(.label(14)).foregroundStyle(accent)
            Text(item.message)
                .font(.label(14, relativeTo: .footnote))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Brand.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }

    // MARK: Contextual Floating Bar

    @ViewBuilder
    private var contextualBar: some View {
        if session.tool == .select, let mark = session.selected {
            selectedMarkBar(mark)
        } else if session.tool == .crop {
            cropBar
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
        let showsColors = mark.kind != .highlight && mark.kind != .redact
        return HStack(spacing: 8) {
            if mark.kind == .redact {
                redactionModeSegments(forSelection: true, iconsOnly: compact)
            }

            if showsColors {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(polishPalette(mark.kind), id: \.0) { color, name in
                            quickColorDot(color, label: name, selected: mark.color == color) {
                                applyQuickColor(color)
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
                        .foregroundStyle(K.ink)
                        .padding(.horizontal, compact ? 9 : 11)
                        .padding(.vertical, 7)
                        .background(K.pearl, in: Capsule())
                        .frame(minHeight: 34)
                }
                .buttonStyle(PolishPressStyle())
                .accessibilityLabel("Edit Text")
            }

            if mark.kind != .highlight && mark.kind != .marker {
                Button {
                    PolishHaptics.light()
                    session.cancelInteraction?()
                    showingInspector = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(Brand.wash, in: Circle())
                }
                .buttonStyle(PolishPressStyle())
                .accessibilityLabel("More Options")
            }

            Rectangle()
                .fill(Brand.hairline)
                .frame(width: 1, height: 20)

            Button(role: .destructive) {
                PolishHaptics.medium()
                session.deleteSelection()
            } label: {
                Image(systemName: "trash.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Brand.danger)
                    .frame(width: 34, height: 34)
                    .background(Brand.danger.opacity(0.14), in: Circle())
            }
            .buttonStyle(PolishPressStyle())
            .accessibilityLabel("Delete Selected Mark")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Brand.hairline, lineWidth: 0.75))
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
                                .font(.label(13, relativeTo: .footnote))
                                .foregroundStyle(selected ? Brand.onSelected : Brand.text)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(Brand.selected)
                                            .matchedGeometryEffect(id: "cropAspectPill", in: contextNamespace)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PolishPressStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            Rectangle()
                .fill(Brand.hairline)
                .frame(width: 1, height: 20)

            Button {
                PolishHaptics.light()
                session.resetCrop()
            } label: {
                Label("Reset", systemImage: "arrow.counterclockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isDefaultCrop ? Color.secondary.opacity(0.5) : Brand.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Brand.wash.opacity(isDefaultCrop ? 0.5 : 1), in: Capsule())
            }
            .buttonStyle(PolishPressStyle())
            .disabled(isDefaultCrop)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Brand.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
    }

    /// A fixed strip keeps the bottom edge of a screenshot reachable while drawing.
    private var redactionModeBar: some View {
        HStack(spacing: 5) {
            modeShortcut("Tap", "hand.tap", .pick)
            modeShortcut("Draw", "rectangle.dashed", .redact)
            if session.tool == .pick {
                Menu {
                    Picker("Detect", selection: $session.scope) {
                        ForEach(RedactScope.allCases, id: \.self) { scope in
                            Text(scope.rawValue).tag(scope)
                        }
                    }
                } label: {
                    modeLabel(session.scope.rawValue, symbol: "scope")
                }.menuOrder(.fixed).accessibilityLabel("Targets, \(session.scope.rawValue)")
            }
            Spacer(minLength: 0)
            redactionModeSegments(forSelection: false, iconsOnly: typeSize.isAccessibilitySize)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Brand.background)
        .overlay(alignment: .top) { Divider() }
    }

    private func modeShortcut(_ name: String, _ icon: String, _ tool: PolishTool) -> some View {
        let active = session.tool == tool
        return Button {
            PolishHaptics.selection()
            session.use(tool)
        } label: {
            ViewThatFits(in: .horizontal) {
                Text(name).font(.label(15, relativeTo: .subheadline)).fixedSize()
                Image(systemName: icon)
            }
            .padding(.horizontal, 10).frame(minWidth: 46, minHeight: 44)
            .foregroundStyle(active ? Brand.onSelected : Brand.text)
            .background(active ? Brand.selected : Brand.wash, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityLabel(name).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func modeLabel(_ title: String, symbol: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                Text(title).font(.label(14, relativeTo: .subheadline))
                Image(systemName: "chevron.down").font(.system(size: 10))
            }.fixedSize()
            Image(systemName: symbol)
        }.padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44).foregroundStyle(Brand.text)
    }

    private struct EditLabelStyle: LabelStyle {
        let iconOnly: Bool
        func makeBody(configuration: Configuration) -> some View {
            if iconOnly { configuration.icon } else { HStack(spacing: 4) { configuration.icon; configuration.title } }
        }
    }

    private func redactionModeSegments(forSelection: Bool, iconsOnly: Bool = false) -> some View {
        let current = forSelection ? (session.selected?.redaction ?? session.ink.redaction) : session.ink.redaction
        return Menu {
            Section("Opaque covers") { options(Mark.Redaction.covers, selected: current, forSelection: forSelection) }
            Section("Effects can leave details visible") { options(Mark.Redaction.effects, selected: current, forSelection: forSelection) }
        } label: {
            HStack(spacing: 5) {
                CoverSample(mode: current)
                if !iconsOnly {
                    Text(current.title).font(.label(14, relativeTo: .subheadline)).lineLimit(1).minimumScaleFactor(0.8)
                }
                Image(systemName: "chevron.down").font(.system(size: 10))
            }
            .padding(.horizontal, 9).frame(minWidth: 44, minHeight: 44).foregroundStyle(Brand.text)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Brand.hairline))
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Cover style, \(current.title)").accessibilityHint(current.explanation)
    }

    @ViewBuilder private func options(_ modes: [Mark.Redaction], selected: Mark.Redaction, forSelection: Bool) -> some View {
        ForEach(modes, id: \.self) { mode in
            Button {
                PolishHaptics.selection()
                session.setInk(mode, \.redaction, on: \.redaction, applyToSelection: forSelection)
            } label: {
                Label {
                    Text(mode.title)
                } icon: {
                    if mode == .pixelate && selected != mode {
                        Image(uiImage: Self.pixelateIcon)
                    } else {
                        Image(systemName: mode == selected ? "checkmark" : mode.symbol)
                    }
                }
            }.accessibilityLabel(mode.title).accessibilityHint(mode.explanation)
        }
    }

    // A native menu otherwise replaces “Pixelate” with the symbol’s “Small Grid” accessibility name.
    private static let pixelateIcon: UIImage = {
        guard let grid = UIImage(systemName: Mark.Redaction.pixelate.symbol) else { return UIImage() }
        return UIGraphicsImageRenderer(size: grid.size).image { _ in grid.draw(at: .zero) }
            .withRenderingMode(.alwaysTemplate)
    }()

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
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func applyQuickColor(_ color: RGBA) {
        PolishHaptics.selection()
        session.setColor(color)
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
                    .foregroundStyle(K.ink)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(K.pearl, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .padding(.leading, 8)
                .accessibilityLabel("Tool, \(session.tool.title)")
            } else {
                toolStrip
            }

            Rectangle()
                .fill(Brand.hairline)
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
                    symbol: "eye.slash",
                    title: "Redact",
                    activeDot: hasRedactions
                ) {
                    PolishHaptics.light()
                    session.cancelInteraction?()
                    if session.tool == .pick || session.tool == .redact || session.selected?.kind == .redact {
                        showingPrivacy = true
                    } else {
                        session.use(.pick)
                    }
                }
            }
            .padding(.trailing, 8)
        }
        .padding(.vertical, 8)
        .background(Brand.card)
        .overlay(alignment: .top) {
            Rectangle().fill(Brand.hairline).frame(height: 0.75)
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
                            .fill(Brand.tint)
                            .frame(width: 6, height: 6)
                            .offset(x: 3, y: -1)
                    }
                }
                if !typeSize.isAccessibilitySize {
                    Text(title)
                        .font(.label(11, relativeTo: .caption2))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(symbol == "eye.slash" && (session.tool == .pick || session.tool == .redact)
                             ? Brand.tint : Brand.text)
            .frame(minWidth: 48, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(title)
    }

    private var toolStrip: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(PolishTool.allCases.filter { $0 != .pick && $0 != .redact }) { tool in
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
                                    .font(selected ? .label(11, relativeTo: .caption2) : .read(11, relativeTo: .caption2))
                                    .fixedSize()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(minWidth: 54, minHeight: 50)
                            .foregroundStyle(selected ? Brand.onSelected : Brand.text)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(Brand.selected)
                                        .matchedGeometryEffect(id: "activeToolPill", in: dockNamespace)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        }
                        .buttonStyle(PolishPressStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(tool)
                    }
                }
                .padding(.horizontal, 10)
            }
            .onChange(of: session.tool) { _, tool in
                withAnimation(quickMotion) {
                    scroll.scrollTo(tool == .pick || tool == .redact ? PolishTool.select : tool, anchor: .center)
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
        if session.tool == .redact { return "Drag to cover. Use Select to adjust a box." }
        guard session.tool == .pick else { return nil }
        if session.findingTapTargets { return "Scanning text, faces, and pictures…" }
        if session.tapScanFailed { return "Couldn’t scan this image. Choose Draw to cover any area." }
        if session.tapTargets?.isEmpty == true { return "No targets found. Choose Draw to cover any area." }
        return "Tap to cover or reveal. Drag to select several."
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
            showToast("Choose what to find in Redact.", symbol: "exclamationmark.circle.fill", tone: .warning)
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
        let retina = session.retina, colors = session.pictureColors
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
        toast = nil
        exportPhase = .preparing
        Task {
            defer { exportPhase = .idle }
            guard let png = await Task.detached(priority: .userInitiated, operation: {
                autoreleasepool { PolishRenderer.png(doc, scale: exportScale, reuseRedactions: false, picture: colors) }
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
                exportPhase = .complete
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
                    exportPhase = .complete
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
                    // Recent already confirms the new copy. Don't show an extra banner over the canvas.
                    exportPhase = .complete
                    if closeAfter {
                        close()
                    } else {
                        showToast("Saved to History", symbol: "checkmark.circle.fill", tone: .success)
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
    @ObservedObject var session: PolishSession
    let dimensions: String
    let canSaveToHistory: Bool
    let onSelect: (PolishExportDestination) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Text("PNG").font(.fact(12)).foregroundStyle(Brand.muted)
                        Spacer()
                        Text(dimensions).font(.fact(12)).foregroundStyle(Brand.text)
                    }
                    .padding(.horizontal, 4)

                    if session.doc.effectCount > 0 {
                        EffectNotice(count: session.doc.effectCount, replace: session.useInkForEffects)
                    }
                    VStack(spacing: 0) {
                        exportRow(
                            title: "Copy Image",
                            subtitle: "Put the edited PNG on your clipboard",
                            symbol: "doc.on.doc.fill",
                            color: K.pearl
                        ) { onSelect(.copy) }
                        Divider().padding(.leading, 58)
                        exportRow(
                            title: "Save to Photos",
                            subtitle: "Add a separate image to your library",
                            symbol: "photo.on.rectangle.angled",
                            color: K.pearl
                        ) { onSelect(.photos) }
                        Divider().padding(.leading, 58)
                        exportRow(
                            title: "Share…",
                            subtitle: "AirDrop, Messages, Files and more",
                            symbol: "square.and.arrow.up",
                            color: K.sandal
                        ) { onSelect(.share) }

                        if canSaveToHistory {
                            Divider().padding(.leading, 58)
                            exportRow(
                                title: "Save to History",
                                subtitle: "Keep both the original and your edit",
                                symbol: "clock.arrow.circlepath",
                                color: K.apricot
                            ) { onSelect(.history) }
                        }
                    }
                    .brandCard(padding: 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(Brand.background.ignoresSafeArea())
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

        .tint(Brand.tint)
    }

    private func exportRow(title: String, subtitle: String, symbol: String, color: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                IconTile(symbol: symbol, color: color, size: 36, filled: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.label(16))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.read(13, relativeTo: .footnote))
                        .foregroundStyle(Brand.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(PolishPressStyle())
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
                                .foregroundStyle(Brand.muted)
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
                                    : Brand.wash.opacity(0.7),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(
                                        isFocused ? Brand.tint.opacity(0.55) : Brand.hairline,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .polishStudioCard()

                    // Quick Color Swatches + Pill Toggle Card
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Style")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Brand.muted)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 38), spacing: 8)], spacing: 8) {
                            ForEach(polishPalette(.text), id: \.0) { color, name in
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
                                .buttonStyle(PolishPressStyle())
                                .accessibilityLabel(name)
                                .accessibilityAddTraits(activeColor == color ? .isSelected : [])
                            }
                        }

                        Divider().overlay(Brand.hairline)

                        Toggle(isOn: Binding(
                            get: { activePill },
                            set: { enabled in
                                PolishHaptics.selection()
                                updatePill(enabled)
                            }
                        )) {
                            HStack(spacing: 10) {
                                IconTile(symbol: "capsule.fill", color: K.pearl, size: 30, filled: true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Pill Background")
                                        .font(.subheadline.weight(.semibold))
                                    Text("Wrap text in a solid rounded badge")
                                        .font(.caption)
                                        .foregroundStyle(Brand.muted)
                                }
                            }
                        }
                        .tint(Brand.tint)
                    }
                    .polishStudioCard()
                }
                .padding(16)
            }
            .background(Brand.background.ignoresSafeArea())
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

        .tint(Brand.tint)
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
                        if showsPalette(kind) {
                            paletteCard
                        }
                        parameters(kind)
                        if session.tool == .select {
                            selectionActionsCard(kind)
                        }
                    } else {
                        VStack(spacing: 10) {
                            IconTile(symbol: "cursorarrow.click.2", color: K.pearl, size: 44, filled: true)
                            Text("Tap a mark on the canvas to edit it.")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Brand.muted)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .polishStudioCard(padding: 24)
                    }
                }
                .padding(16)
            }
            .background(Brand.background.ignoresSafeArea())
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
                    get: { session.selected?.color ?? session.ink.color(for: kind) },
                    set: { session.setColor($0, commit: colorStart == nil) }
                )) { showingColors = false }
            }
            .onDisappear { finishSlider() }
        }

        .tint(Brand.tint)
    }

    private func showsPalette(_ kind: Mark.Kind) -> Bool {
        switch kind {
        case .highlight: false
        case .redact: activeRedaction == .solid
        // Every magnifier starts with a white rim, and only one that's there can be changed.
        case .loupe: session.selected != nil
        default: true
        }
    }

    private var cropCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Aspect Ratio")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.muted)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                ForEach(PolishCropAspect.allCases) { aspect in
                    let selected = session.cropAspect == aspect
                    Button {
                        PolishHaptics.selection()
                        session.setAspect(aspect)
                    } label: {
                        Text(aspect.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selected ? K.ink : .primary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(
                                selected ? K.pearl : Brand.wash,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(PolishPressStyle())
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
                    .background(Brand.wash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(PolishPressStyle())
        }
        .polishStudioCard()
    }

    private var redactionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Redaction Style")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.muted)
            CoverChoices(current: activeRedaction) { mode in
                session.setInk(mode, \.redaction, on: \.redaction)
            }
            if session.doc.effectCount > 0 {
                EffectNotice(count: session.doc.effectCount, replace: session.useInkForEffects)
            }
        }
        .polishStudioCard()
    }

    private var paletteCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Color")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.muted)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 8)], spacing: 8) {
                ForEach(polishPalette(kind), id: \.0) { color, name in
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
                        .background(Brand.wash, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PolishPressStyle())
                .accessibilityLabel("Custom Color")
            }
        }
        .polishStudioCard()
    }

    @ViewBuilder private func parameters(_ kind: Mark.Kind) -> some View {
        if kind == .redact {
            redactionCard
        } else if kind == .highlight {
            if session.tool == .highlight { tip("light.max", "Drag around an area on the screenshot to spotlight it.") }
        } else if kind == .marker {
            if session.tool == .marker { tip("highlighter", "Drag along the words and it fits their line. They stay readable on light and dark screenshots.") }
        } else if kind == .loupe {
            zoomCard
            if session.tool == .loupe {
                tip("plus.magnifyingglass", "Tap what you want enlarged, or drag out from its middle. Covered areas stay covered in the glass.")
            }
        } else {
            markAppearanceCard(kind)
        }
    }

    private func tip(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, color: K.apricot, size: 36, filled: true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Brand.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .polishStudioCard()
    }

    private var zoomCard: some View {
        let zoom = Binding(get: { session.selected?.size ?? session.ink.zoom },
                           set: { session.setInk($0, \.zoom, on: \.size, commitChange: sliderStart == nil) })
        return slider("Zoom", zoom, range: Mark.zoom, step: 0.1, readout: Double(zoom.wrappedValue).formatted(.number.precision(.fractionLength(1))) + "×")
            .polishStudioCard()
    }

    private func markAppearanceCard(_ kind: Mark.Kind) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Appearance")
                .font(.caption.weight(.bold))
                .foregroundStyle(Brand.muted)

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
                .buttonStyle(MobileButton())
            }
            Button(role: .destructive) {
                PolishHaptics.medium()
                session.deleteSelection()
                dismiss()
            } label: {
                Label("Delete Mark", systemImage: "trash.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Brand.danger)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(Brand.danger.opacity(0.12), in: Capsule())
            }
            .buttonStyle(PolishPressStyle())
        }
        .polishStudioCard()
    }

    private func swatch(_ color: RGBA, label: String) -> some View {
        let current = session.selected?.color ?? session.ink.color(for: kind)
        return Button {
            PolishHaptics.selection()
            session.setColor(color)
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
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(current == color ? .isSelected : [])
    }

    private func slider(_ title: String, _ binding: Binding<CGFloat>, range: ClosedRange<CGFloat>, suffix: String) -> some View {
        slider(title, binding, range: range, step: 1, readout: "\(Int(binding.wrappedValue.rounded())) \(suffix)")
    }

    private func slider(_ title: String, _ binding: Binding<CGFloat>, range: ClosedRange<CGFloat>, step: CGFloat, readout: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(readout)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(Brand.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Brand.wash, in: Capsule())
            }
            Slider(value: binding, in: range, step: step) { Text(title) } onEditingChanged: { editing in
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
