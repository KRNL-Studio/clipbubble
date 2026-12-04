import Photos
import SwiftUI
import UniformTypeIdentifiers

struct PolishEditor: View {
    let url: URL
    let preferences: PolishPreferences
    var memoryLimited = false
    var onClose: (() -> Void)?
    var saveToHistory: ((Data) async -> Bool)?
    @Environment(\.dismiss) private var dismiss
    @State private var session: PolishSession?
    @State private var failedToOpen = false

    var body: some View {
        Group {
            if let session {
                PolishWorkspace(session: session, close: close, memoryLimited: memoryLimited, saveToHistory: saveToHistory)
            } else if failedToOpen {
                ContentUnavailableView {
                    Label("Couldn’t open image", systemImage: "photo.badge.exclamationmark")
                } actions: {
                    Button("Close", action: close).frame(minHeight: 44)
                }
            } else {
                ProgressView("Opening image…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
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

private struct PolishWorkspace: View {
    private enum Destination {
        case copy, photos, share, history
    }

    @ObservedObject var session: PolishSession
    let close: () -> Void
    let memoryLimited: Bool
    let saveToHistory: ((Data) async -> Bool)?

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingInspector = false
    @State private var showingStyle = false
    @State private var showingPrivacy = false
    @State private var privacyWork: PolishPrivacyAction?
    @State private var privacyStatus: String?
    @State private var textAfterInspector: Mark?
    @State private var showingExport = false
    @State private var discard = false
    @State private var working = false
    @State private var error: String?
    @State private var sharing: PolishShareFile?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .disabled(showingStyle)
            Divider()
            GeometryReader { geometry in
                PolishCanvas(session: session,
                             acceptsInput: !working && privacyWork == nil && !showingPrivacy
                                && !showingInspector && !showingStyle && session.textRequest == nil
                                && sharing == nil && !showingExport && !discard && error == nil,
                             showsStylePreview: showingStyle,
                             copy: { export(.copy) },
                             save: { export(saveToHistory == nil ? .photos : .history) }, close: cancel,
                             privacyAction: handlePrivacy)
                    .padding(.bottom, showingStyle ? geometry.size.height * 0.52 : 0)
            }
            .animation(.easeInOut(duration: 0.24), value: showingStyle)
            .background(Color(uiColor: .secondarySystemBackground))
            .clipped()
            .overlay {
                if working || privacyWork != nil {
                    ProgressView(privacyWork?.progress ?? "Preparing image…")
                        .padding(18)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .overlay(alignment: .bottom) {
                if let message = privacyStatus ?? tapHelp {
                    Text(message)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                }
            }
            Divider()
            tools
                .disabled(showingStyle)
        }
        .background(Color(uiColor: .systemBackground))
        .disabled(working || privacyWork != nil)
        .interactiveDismissDisabled()
        .task(id: privacyStatus) {
            guard privacyStatus != nil else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            privacyStatus = nil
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
        }
        .sheet(isPresented: $showingStyle) {
            PolishStylePane(session: session)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .sheet(isPresented: $showingPrivacy) {
            PolishPrivacyPane(session: session, start: handlePrivacy)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        }
        .sheet(item: $sharing) { file in
            PolishShareSheet(file: file)
        }
        .confirmationDialog("Export polished image", isPresented: $showingExport, titleVisibility: .visible) {
            Button("Copy") { export(.copy) }
            Button("Save to Photos") { export(.photos) }
            Button("Share") { export(.share) }
            if saveToHistory != nil { Button("Save to History") { export(.history) } }
        }
        .confirmationDialog("Discard your edits?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard Edits", role: .destructive, action: close)
            Button("Keep Editing", role: .cancel) {}
        }
        .sheet(isPresented: Binding(
            get: { session.textRequest != nil },
            set: { if !$0 { session.textRequest = nil } }
        )) {
            NavigationStack {
                Form {
                    TextField("Annotation", text: $session.textDraft, axis: .vertical)
                        .lineLimit(4...8)
                }
                .navigationTitle("Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { session.textRequest = nil }.frame(minHeight: 44)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply", action: session.applyText)
                            .frame(minHeight: 44)
                            .disabled(session.textDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Couldn’t export image", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Button(action: cancel) {
                if typeSize.isAccessibilitySize {
                    Image(systemName: "xmark").font(.system(size: 25)).frame(width: 44, height: 44)
                } else {
                    Text("Cancel").padding(.horizontal, 5).frame(minHeight: 44)
                }
            }
            .accessibilityLabel("Cancel")

            Spacer(minLength: 0)
            Button(action: session.undo) {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 22)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Undo")
            .disabled(!session.history.canUndo)
            Button(action: session.redo) {
                Image(systemName: "arrow.uturn.forward").font(.system(size: 22)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Redo")
            .disabled(!session.history.canRedo)
            Spacer(minLength: 0)

            Button {
                session.cancelInteraction?()
                showingExport = true
            } label: {
                if typeSize.isAccessibilitySize {
                    Image(systemName: "checkmark").font(.system(size: 25)).frame(width: 44, height: 44)
                } else {
                    Text("Done").fontWeight(.semibold).padding(.horizontal, 5).frame(minHeight: 44)
                }
            }
            .accessibilityLabel("Done")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
    }

    private var tools: some View {
        HStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                Menu {
                    ForEach(PolishTool.allCases) { tool in
                        Button { session.use(tool) } label: {
                            Label(tool.title, systemImage: session.tool == tool ? "checkmark" : tool.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: session.tool.symbol)
                            .font(.system(size: 24))
                            .accessibilityHidden(true)
                        Text(session.tool.title).lineLimit(1).minimumScaleFactor(0.75)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 15))
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Tool, \(session.tool.title)")
            } else {
                toolStrip
            }
            Divider().frame(height: 32)
            Button {
                session.cancelInteraction?()
                showingInspector = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 22))
                    .frame(width: 54, height: 52)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool Options")
            Button {
                if session.tool == .crop { session.use(.select) }
                session.cancelInteraction?()
                showingStyle = true
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "paintpalette").font(.system(size: 20))
                    if !typeSize.isAccessibilitySize { Text("Style").font(.caption2) }
                }
                .frame(width: 53, height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Style")
            Button {
                session.cancelInteraction?()
                showingPrivacy = true
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "shield.lefthalf.filled").font(.system(size: 20))
                    if !typeSize.isAccessibilitySize { Text("Privacy").font(.caption2) }
                }
                .frame(width: 53, height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Privacy")
        }
        .padding(.vertical, 6)
    }

    private var toolStrip: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(PolishTool.allCases) { tool in
                        Button {
                            session.use(tool)
                        } label: {
                            VStack(spacing: 5) {
                                Image(systemName: tool.symbol)
                                    .font(.body.weight(.medium))
                                Text(tool.title)
                                    .font(.caption2.weight(.medium))
                                    .fixedSize()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(minWidth: 53, minHeight: 52)
                            .foregroundStyle(session.tool == tool ? Color.accentColor : .primary)
                            .background(session.tool == tool ? Color.accentColor.opacity(0.14) : .clear,
                                        in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(session.tool == tool ? .isSelected : [])
                        .id(tool)
                    }
                }
                .padding(.horizontal, 10)
            }
            .scrollIndicators(.hidden)
            .onChange(of: session.tool) { _, tool in
                withAnimation(.easeOut(duration: 0.18)) { scroll.scrollTo(tool, anchor: .center) }
            }
        }
    }

    private func cancel() {
        session.cancelInteraction?()
        if session.history.canUndo { discard = true } else { close() }
    }

    private func editSelectedText() {
        textAfterInspector = session.selected
        showingInspector = false
    }

    private var tapHelp: String? {
        guard session.tool == .pick else { return nil }
        if session.findingTapTargets { return "Looking for text, faces, and pictures…" }
        if session.tapScanFailed { return "Couldn’t scan this image. Use Redact to draw a cover." }
        if session.tapTargets?.isEmpty == true { return "No targets found. Use Redact to draw a cover." }
        return "Tap to cover or uncover. Hold to choose a word, or drag across several items."
    }

    private func handlePrivacy(_ action: PolishPrivacyAction) {
        guard !working, privacyWork == nil else { return }
        if action == .hide, session.sensitiveKinds.isEmpty && !session.hideFaces {
            privacyStatus = "Choose a category or Faces in Privacy."
            return
        }
        session.cancelInteraction?()
        if session.tool == .crop { session.use(.select) }
        let doc = session.input.original(session.doc)
        let kinds = session.sensitiveKinds, faces = session.hideFaces
        privacyStatus = nil
        privacyWork = action
        Task {
            defer { privacyWork = nil }
            let message: String
            do {
                switch action {
                case .hide:
                    let rectangles = try await session.vision.sensitive(kinds: kinds, faces: faces)
                    let replacedCovers = session.doc.marks.contains(where: \.auto)
                    let hidden = session.replaceAutoRedactions(rectangles)
                    if rectangles.isEmpty {
                        message = replacedCovers ? "No matches. Previous automatic covers removed." : "No sensitive information found."
                    } else if hidden == 0 {
                        message = "No sensitive information in this crop."
                    } else {
                        message = hidden == 1 ? "Covered 1 item." : "Covered \(hidden) items."
                    }
                case .read:
                    let text = try await session.vision.text(in: doc)
                    if text.isEmpty {
                        message = "No visible text found."
                    } else {
                        UIPasteboard.general.string = text
                        message = "Text copied."
                    }
                }
            } catch PolishVision.Failure.tooLarge {
                message = "Open this image in ClipBubble to scan it at full size."
            } catch {
                message = action == .hide ? "Couldn’t check the image." : "Couldn’t read text in this image."
            }
            privacyStatus = message
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func export(_ destination: Destination) {
        guard !working, privacyWork == nil else { return }
        session.cancelInteraction?()
        let doc = session.input.original(session.doc)
        let retina = session.retina
        if memoryLimited && !PolishActionMemory.allowsExport(doc, size: session.input.originalSize, retina: retina) {
            error = "This image is too large to export from the share sheet. Choose a smaller output size or open it in ClipBubble."
            return
        }
        working = true
        let reuseRedactions = !memoryLimited
        Task {
            defer { working = false }
            guard let png = await Task.detached(priority: .userInitiated, operation: {
                autoreleasepool { PolishRenderer.png(doc, retina: retina, reuseRedactions: reuseRedactions) }
            }).value else {
                error = memoryLimited ? "The shared image couldn’t be rendered." : "The source image may have been removed from ClipBubble."
                return
            }
            switch destination {
            case .copy:
                UIPasteboard.general.setData(png, forPasteboardType: UTType.png.identifier)
                close()
            case .photos:
                let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard access == .authorized || access == .limited else {
                    error = "Allow ClipBubble to add photos in Settings, then try again."
                    return
                }
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        let request = PHAssetCreationRequest.forAsset()
                        request.addResource(with: .photo, data: png, options: nil)
                    }
                    close()
                } catch {
                    self.error = "Photos couldn’t save this image. \(error.localizedDescription)"
                }
            case .share:
                do {
                    sharing = try PolishShareFile(png: png, source: doc.source)
                } catch {
                    self.error = "The image couldn’t be prepared for sharing."
                }
            case .history:
                if await saveToHistory?(png) == true {
                    close()
                } else {
                    error = "ClipBubble couldn’t save a copy to history."
                }
            }
        }
    }
}

private struct PolishInspector: View {
    @ObservedObject var session: PolishSession
    let editText: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showingColors = false
    @State private var sliderStart: PolishDoc?
    @State private var colorStart: PolishDoc?

    private var kind: Mark.Kind? { session.tool == .select ? session.selected?.kind : session.tool.mark }
    private let paletteNames = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "White", "Black"]

    var body: some View {
        NavigationStack {
            Form {
                if session.tool == .crop {
                    Section("Aspect Ratio") {
                        Picker("Aspect Ratio", selection: Binding(get: { session.cropAspect }, set: session.setAspect)) {
                            ForEach(PolishCropAspect.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Button("Reset Crop", action: session.resetCrop).frame(minHeight: 44)
                    }
                } else if session.tool == .pick {
                    Section("Redaction") { redactionMode }
                } else if let kind {
                    if kind != .highlight && (kind != .redact || session.selected?.redaction == .solid) {
                        palette
                    }
                    parameters(kind)
                    if session.tool == .select {
                        Section {
                            if kind == .text {
                                Button("Edit Text", action: editText).frame(minHeight: 44)
                            }
                            Button("Delete Mark", role: .destructive) {
                                session.deleteSelection()
                                dismiss()
                            }
                            .frame(minHeight: 44)
                        }
                    }
                } else {
                    Section {
                        Text("Tap a mark on the canvas to edit it.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(session.tool == .select ? "Selection" : session.tool.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minHeight: 44)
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
    }

    private var palette: some View {
        Section("Color") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 8) {
                ForEach(Array(zip(RGBA.palette, paletteNames)), id: \.0) { color, name in
                    swatch(color, label: name)
                }
                Button {
                    colorStart = session.doc
                    showingColors = true
                } label: {
                    Image(systemName: "eyedropper.halffull")
                        .font(.system(size: 18))
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Custom Color")
            }
            .padding(.vertical, 5)
        }
    }

    private var redactionMode: some View {
        Picker("Mode", selection: ink(\.redaction, mark: \.redaction)) {
            ForEach(Mark.Redaction.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
        }
    }

    @ViewBuilder private func parameters(_ kind: Mark.Kind) -> some View {
        if kind == .redact {
            Section("Redaction") { redactionMode }
        } else if kind == .highlight {
            if session.tool == .highlight {
                Section { Text("Drag around an area to spotlight it.") }
            }
        } else {
            markAppearance(kind)
        }
    }

    private func markAppearance(_ kind: Mark.Kind) -> some View {
        Section("Appearance") {
            if kind == .text || kind == .step {
                slider("Size", dimension(\.size, mark: \.size), range: 4...240)
            } else if kind != .measure || session.tool == .select {
                slider("Width", dimension(\.width, mark: \.width), range: 1...32)
            }

            if kind == .rect || kind == .ellipse {
                Picker("Fill", selection: ink(\.fill, mark: \.fill)) {
                    Text("Outline").tag(Mark.Fill.stroke)
                    Text("Tinted").tag(Mark.Fill.both)
                    Text("Filled").tag(Mark.Fill.fill)
                }
            }
            if kind == .arrow { Toggle("Double Head", isOn: ink(\.doubleHead, mark: \.doubleHead)) }
            if kind == .text { Toggle("Pill", isOn: ink(\.pill, mark: \.pill)) }
        }
    }

    private func swatch(_ color: RGBA, label: String) -> some View {
        let current = session.selected?.color ?? session.ink.color
        return Button {
            applyColor(color, commit: true)
        } label: {
            Circle()
                .fill(Color(uiColor: color.ui))
                .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5))
                .overlay {
                    if current == color {
                        Image(systemName: "checkmark")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Color(uiColor: color.contrast.ui))
                    }
                }
                .frame(width: 33, height: 33)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(current == color ? .isSelected : [])
    }

    private func slider(_ title: String, _ binding: Binding<CGFloat>, range: ClosedRange<CGFloat>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: Int(binding.wrappedValue.rounded()).formatted())
            Slider(value: binding, in: range, step: 1) { Text(title) } onEditingChanged: { editing in
                if editing {
                    sliderStart = session.doc
                } else {
                    finishSlider()
                }
            }
            .frame(minHeight: 44)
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

    init(png: Data, source: URL) throws {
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

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
    }

    func updateUIViewController(_ view: UIActivityViewController, context: Context) {}
}
