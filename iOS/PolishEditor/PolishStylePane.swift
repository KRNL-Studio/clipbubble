import SwiftUI

struct PolishStylePane: View {
    private enum Background: String, CaseIterable, Identifiable {
        case none = "None"
        case solid = "Solid"
        case gradient = "Gradient"
        case blurred = "Blurred"

        var id: Self { self }
    }

    private struct SolidSwatch: Identifiable {
        let id: String
        let label: String
        let color: RGBA
    }

    private static let solidSwatches: [SolidSwatch] = [
        SolidSwatch(id: "white", label: "White", color: .white),
        SolidSwatch(id: "cloud", label: "Soft Cloud", color: RGBA(hex: 0xF2F2F7)),
        SolidSwatch(id: "sky", label: "Pastel Sky", color: RGBA(hex: 0xD8EBFF)),
        SolidSwatch(id: "slate", label: "Slate", color: RGBA(hex: 0x334155)),
        SolidSwatch(id: "charcoal", label: "Dark Gray", color: RGBA(hex: 0x1C1C1E)),
        SolidSwatch(id: "black", label: "Black", color: .black)
    ]

    @ObservedObject var session: PolishSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var styleNamespace

    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var managingPresets = false
    @State private var editingColor = false
    @State private var beforeSlider: PolishDoc?
    @State private var beforeColor: PolishDoc?
    @State private var rememberedSolid = RGBA.white
    @State private var rememberedGradient = 0

    private var motion: Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    presetsSection
                    backgroundCard
                    layoutCard
                    outputCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(PolishTheme.background.ignoresSafeArea())
            .navigationTitle("Style")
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
            .alert("Save Style Preset", isPresented: $namingPreset) {
                TextField("Preset name", text: $presetName)
                Button("Cancel", role: .cancel) {}
                Button(replacingPreset ? "Update" : "Save") {
                    PolishHaptics.success()
                    session.savePreset(named: presetName)
                }
                .disabled(invalidPresetName)
            } message: {
                Text("Reuse this background, padding, frame, and output size anytime.")
            }
            .sheet(isPresented: $editingColor, onDismiss: {
                if let beforeColor { session.commit(beforeColor) }
                beforeColor = nil
            }) {
                PolishColorPicker(color: Binding(
                    get: { rememberedSolid },
                    set: {
                        rememberedSolid = $0
                        session.applyStyle(\.background, .solid($0), commit: false)
                    }
                )) { editingColor = false }
            }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
        .onAppear { rememberBackground(session.doc.style.background) }
        .onDisappear { finishSlider() }
        .onChange(of: session.doc.style.background) { _, value in rememberBackground(value) }
        .onChange(of: session.savedPresets.isEmpty) { _, isEmpty in
            if isEmpty { managingPresets = false }
        }
    }

    // MARK: Output Size Formatting

    private var outputSize: String {
        var doc = session.doc
        doc.marks = []
        doc = session.input.original(doc)
        let scale = PolishRenderer.exportScale(for: doc.style, retina: session.retina)
        let size = PolishLayout(doc: doc, scale: scale).canvas
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return "Unavailable" }
        return "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px"
    }

    private var invalidPresetName: Bool {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || PolishPreset.builtIn.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var replacingPreset: Bool {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.savedPresets.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var matchingPreset: String? {
        (PolishPreset.builtIn + session.savedPresets).first { $0.style == session.doc.style }?.name
    }

    // MARK: Presets Strip

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Presets")
                    .font(.headline.weight(.bold))
                Text(matchingPreset ?? "Custom")
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
                    .foregroundStyle(matchingPreset == nil ? .secondary : PolishTheme.ink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        matchingPreset == nil ? PolishTheme.wash : PolishTheme.sky,
                        in: Capsule()
                    )
                Spacer()
                if !session.savedPresets.isEmpty {
                    Button {
                        PolishHaptics.selection()
                        withAnimation(motion) { managingPresets.toggle() }
                    } label: {
                        Text(managingPresets ? "Done" : "Edit")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(managingPresets ? PolishTheme.ink : PolishTheme.tint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                managingPresets ? PolishTheme.sky : PolishTheme.wash,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(PolishScaleButtonStyle())
                }
                Button {
                    PolishHaptics.light()
                    presetName = ""
                    namingPreset = true
                } label: {
                    Label("Save", systemImage: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(PolishTheme.tint)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(PolishTheme.wash, in: Capsule())
                }
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel("Save Current Style as Preset")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(PolishPreset.builtIn) { preset in
                        presetCard(preset, removable: false)
                    }
                    ForEach(session.savedPresets) { preset in
                        presetCard(preset, removable: true)
                    }
                    savePresetTile
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
            }
        }
        .polishStudioCard(padding: 14)
    }

    private func presetCard(_ preset: PolishPreset, removable: Bool) -> some View {
        let selected = session.doc.style == preset.style
        return ZStack(alignment: .topTrailing) {
            Button {
                PolishHaptics.selection()
                withAnimation(motion) { session.applyPreset(preset) }
            } label: {
                VStack(spacing: 7) {
                    presetThumbnail(preset.style)
                        .frame(width: 76, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(
                                    selected ? PolishTheme.tint : PolishTheme.hairline,
                                    lineWidth: selected ? 2.5 : 1
                                )
                        )
                        .overlay(alignment: .bottomTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(PolishTheme.tint, Color.white)
                                    .offset(x: -5, y: -5)
                                    .transition(.scale.combined(with: .opacity))
                            }
                        }

                    Text(preset.name)
                        .font(.caption.weight(selected ? .bold : .semibold))
                        .foregroundStyle(selected ? PolishTheme.tint : .primary)
                        .lineLimit(1)
                        .frame(width: 76)
                }
            }
            .buttonStyle(PolishScaleButtonStyle(scale: 0.94))
            .accessibilityLabel("\(preset.name) preset")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu {
                if removable {
                    Button(role: .destructive) {
                        PolishHaptics.warning()
                        withAnimation(motion) { session.removePreset(preset) }
                    } label: {
                        Label("Delete Preset", systemImage: "trash")
                    }
                }
            }

            if removable && managingPresets {
                Button(role: .destructive) {
                    PolishHaptics.warning()
                    withAnimation(motion) { session.removePreset(preset) }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(Color.white, PolishTheme.danger)
                        .background(Circle().fill(Color.white).padding(3))
                }
                .offset(x: 5, y: -5)
                .buttonStyle(PolishScaleButtonStyle())
                .accessibilityLabel("Delete \(preset.name)")
                .transition(.scale.combined(with: .opacity))
            }
        }
    }

    private var savePresetTile: some View {
        Button {
            PolishHaptics.light()
            presetName = ""
            namingPreset = true
        } label: {
            VStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(PolishTheme.wash.opacity(0.65))
                    .frame(width: 76, height: 58)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(PolishTheme.tint.opacity(0.4), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    )
                    .overlay {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(PolishTheme.tint)
                    }
                Text("Save New")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 76)
            }
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.94))
        .accessibilityLabel("Save Current Style")
    }

    private func presetThumbnail(_ style: PolishStyle) -> some View {
        let inset: CGFloat = style.background == .none && style.padding == 0
            ? 0
            : max(5, min(14, style.padding * 95))
        let corner: CGFloat = style.background == .none && style.padding == 0
            ? 0
            : max(3, min(10, style.radius * 260))

        return ZStack {
            presetBackdrop(style.background)

            VStack(spacing: 0) {
                if style.frame != .none {
                    HStack(spacing: 2.5) {
                        Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 3.5, height: 3.5)
                        Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 3.5, height: 3.5)
                        Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 3.5, height: 3.5)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 8)
                    .background(style.frame == .dark ? Color(white: 0.18) : Color(white: 0.94))
                }

                // Mini screenshot card representation
                VStack(alignment: .leading, spacing: 3) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(style.frame == .dark ? Color.white.opacity(0.24) : PolishTheme.tint.opacity(0.25))
                        .frame(width: 24, height: 4)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(style.frame == .dark ? Color.white.opacity(0.14) : Color.secondary.opacity(0.2))
                        .frame(maxWidth: .infinity, maxHeight: 3)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(style.frame == .dark ? Color.white.opacity(0.12) : Color.secondary.opacity(0.14))
                        .frame(width: 30, height: 3)
                }
                .padding(5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(style.frame == .dark ? Color(white: 0.13) : Color.white)
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(Color.black.opacity(style.frame == .dark ? 0.45 : 0.08), lineWidth: 0.5)
            )
            .shadow(
                color: Color.black.opacity(style.background == .none ? 0 : Double(style.shadow) * 0.35),
                radius: 4 * style.shadow,
                y: 2 * style.shadow
            )
            .padding(inset)
        }
    }

    @ViewBuilder
    private func presetBackdrop(_ background: PolishStyle.Background) -> some View {
        switch background {
        case .none:
            PolishTheme.wash
        case .solid(let rgba):
            Color(uiColor: rgba.ui)
        case .gradient(let index):
            let clamped = min(max(index, 0), Gradients.all.count - 1)
            LinearGradient(
                colors: Gradients.all[clamped].colors.map { Color(uiColor: $0.ui) },
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .blurred:
            LinearGradient(
                colors: [PolishTheme.sky.opacity(0.7), PolishTheme.lavender.opacity(0.75), PolishTheme.peach.opacity(0.65)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .overlay(.ultraThinMaterial)
        }
    }

    // MARK: Background Studio Card

    private var backgroundCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Background")
                    .font(.headline.weight(.bold))
                Spacer()
                if case .gradient = session.doc.style.background {
                    Text(Gradients.all[rememberedGradient].name)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(PolishTheme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(PolishTheme.sky, in: Capsule())
                }
            }

            // Custom segmented pill picker
            HStack(spacing: 4) {
                ForEach(Background.allCases) { kind in
                    let selected = backgroundKind == kind
                    Button {
                        PolishHaptics.selection()
                        withAnimation(motion) { chooseBackground(kind) }
                    } label: {
                        Text(kind.rawValue)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(selected ? PolishTheme.ink : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(PolishTheme.sky)
                                        .matchedGeometryEffect(id: "bgSegment", in: styleNamespace)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PolishScaleButtonStyle(scale: 0.96))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(PolishTheme.wash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            switch session.doc.style.background {
            case .solid:
                // Each swatch shares the row's width, so six presets and the picker fit a 320pt iPhone SE card
                // without spilling past its edge (fixed 40pt slots plus spacing overflowed on 375pt screens).
                HStack(spacing: 0) {
                    ForEach(Self.solidSwatches) { item in
                        solidSwatch(item.color, label: item.label)
                    }
                    Button {
                        PolishHaptics.light()
                        beforeColor = session.doc
                        editingColor = true
                    } label: {
                        Circle()
                            .fill(Color(uiColor: rememberedSolid.ui))
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                            .overlay {
                                Image(systemName: "eyedropper.halffull")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color(uiColor: rememberedSolid.contrast.ui))
                            }
                            .frame(width: 34, height: 34)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PolishScaleButtonStyle(scale: 0.9))
                    .accessibilityLabel("Custom Background Color")
                }

            case .gradient:
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(Gradients.all.indices, id: \.self) { index in
                        let gradient = Gradients.all[index]
                        let selected = rememberedGradient == index
                        Button {
                            PolishHaptics.selection()
                            withAnimation(motion) {
                                session.applyStyle(\.background, .gradient(index))
                            }
                        } label: {
                            ZStack(alignment: .bottomLeading) {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: gradient.colors.map { Color(uiColor: $0.ui) },
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(height: 52)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(
                                                selected ? PolishTheme.tint : Color.white.opacity(0.24),
                                                lineWidth: selected ? 2.5 : 0.75
                                            )
                                    )
                                    .overlay(alignment: .topTrailing) {
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 16, weight: .bold))
                                                .foregroundStyle(PolishTheme.tint, Color.white)
                                                .padding(5)
                                                .transition(.scale.combined(with: .opacity))
                                        }
                                    }

                                Text(gradient.name)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color(uiColor: gradient.colors[0].contrast.ui))
                                    .padding(.horizontal, 7)
                                    .padding(.bottom, 5)
                            }
                        }
                        .buttonStyle(PolishScaleButtonStyle(scale: 0.94))
                        .accessibilityLabel("\(gradient.name) gradient")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }

            case .blurred:
                HStack(spacing: 10) {
                    PolishIconTile(symbol: "sparkles.rectangle.stack.fill", color: PolishTheme.lavender, size: 32, filled: true)
                    Text("Softly blurs your screenshot to create a matching ambient backdrop.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)

            case .none:
                HStack(spacing: 10) {
                    PolishIconTile(symbol: "photo", color: PolishTheme.cloud, size: 32, filled: true)
                    Text("Exports your screenshot edge-to-edge without an outer canvas.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .polishStudioCard()
    }

    private func solidSwatch(_ color: RGBA, label: String) -> some View {
        let selected = rememberedSolid == color
        return Button {
            PolishHaptics.selection()
            withAnimation(motion) {
                session.applyStyle(\.background, .solid(color))
            }
        } label: {
            Circle()
                .fill(Color(uiColor: color.ui))
                .overlay(
                    Circle().strokeBorder(
                        selected ? PolishTheme.tint : Color.primary.opacity(0.18),
                        lineWidth: selected ? 2.5 : 0.75
                    )
                )
                .overlay {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color(uiColor: color.contrast.ui))
                    }
                }
                .frame(width: 34, height: 34)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.9))
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Layout & Window Frame Card

    private var layoutCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Layout & Frame")
                .font(.headline.weight(.bold))

            styleSlider("Padding", symbol: "arrow.up.left.and.arrow.down.right", key: \.padding, range: 0...0.25)
            styleSlider("Corners", symbol: "square.on.square.intersection.dashed", key: \.radius, range: 0...0.08)
            styleSlider("Shadow", symbol: "shadow", key: \.shadow, range: 0...1)

            Divider().overlay(PolishTheme.hairline)

            VStack(alignment: .leading, spacing: 10) {
                Text("Window Frame")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    ForEach(PolishStyle.Frame.allCases, id: \.self) { frame in
                        frameChip(frame)
                    }
                }
            }
        }
        .polishStudioCard()
    }

    private func frameChip(_ frame: PolishStyle.Frame) -> some View {
        let selected = session.doc.style.frame == frame
        return Button {
            PolishHaptics.selection()
            withAnimation(motion) { session.applyStyle(\.frame, frame) }
        } label: {
            VStack(spacing: 7) {
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(frame == .dark ? Color(white: 0.16) : Color.white)
                        .frame(height: 30)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                        )

                    if frame != .none {
                        HStack(spacing: 3) {
                            Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 5, height: 5)
                            Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 5, height: 5)
                            Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 5, height: 5)
                            Spacer()
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 11)
                        .background(
                            (frame == .dark ? Color(white: 0.24) : Color(white: 0.92)),
                            in: UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8)
                        )
                    }
                }
                .padding(.horizontal, 10)

                Text(frame.rawValue.capitalized)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(selected ? PolishTheme.ink : .primary)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                selected ? PolishTheme.sky : PolishTheme.wash,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? PolishTheme.tint.opacity(0.6) : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(PolishScaleButtonStyle(scale: 0.95))
        .accessibilityLabel("\(frame.rawValue.capitalized) window frame")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func styleSlider(_ title: String, symbol: String, key: WritableKeyPath<PolishStyle, CGFloat>,
                             range: ClosedRange<CGFloat>) -> some View {
        let value = Double(session.doc.style[keyPath: key]).formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(PolishTheme.tint)
                    .frame(width: 18)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(value)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(PolishTheme.wash, in: Capsule())
            }
            .accessibilityHidden(true)

            Slider(value: style(key), in: range) { Text(title) } onEditingChanged: { editing in
                if editing {
                    beforeSlider = session.doc
                } else {
                    finishSlider()
                }
            }
            .accessibilityValue(value)
            .frame(minHeight: 34)
        }
    }

    // MARK: Output Size & Resolution Card

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Output Size")
                    .font(.headline.weight(.bold))
                Spacer()
                Text(outputSize)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(PolishTheme.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(PolishTheme.sky, in: Capsule())
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PolishStyle.Size.allCases, id: \.self) { option in
                        let selected = session.doc.style.size == option
                        Button {
                            PolishHaptics.selection()
                            withAnimation(motion) { session.applyStyle(\.size, option) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: sizeSymbol(option))
                                    .font(.caption2.weight(.bold))
                                Text(option.title)
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(selected ? PolishTheme.ink : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                selected ? PolishTheme.sky : PolishTheme.wash,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(PolishScaleButtonStyle(scale: 0.94))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }

            if session.doc.style.size.pixels == nil {
                Divider().overlay(PolishTheme.hairline)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Resolution")
                            .font(.subheadline.weight(.semibold))
                        Text(session.retina ? "Full crisp detail (2×)" : "Smaller file size (1×)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Resolution", selection: Binding(
                        get: { session.retina },
                        set: { value in
                            PolishHaptics.selection()
                            session.retina = value
                        }
                    )) {
                        Text("1×").tag(false)
                        Text("2×").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 116)
                }
            }
        }
        .polishStudioCard()
    }

    private func sizeSymbol(_ size: PolishStyle.Size) -> String {
        switch size {
        case .auto: "aspectratio"
        case .wide: "rectangle.ratio.16.to.9"
        case .classic: "rectangle.ratio.4.to.3"
        case .square: "square"
        case .tall: "rectangle.portrait"
        case .x: "bubble.left.and.text.bubble.right"
        case .linkedin: "briefcase"
        }
    }

    // MARK: State Helpers

    private var backgroundKind: Background {
        switch session.doc.style.background {
        case .none: .none
        case .solid: .solid
        case .gradient: .gradient
        case .blurred: .blurred
        }
    }

    private func chooseBackground(_ kind: Background) {
        let value: PolishStyle.Background = switch kind {
        case .none: .none
        case .solid: .solid(rememberedSolid)
        case .gradient: .gradient(rememberedGradient)
        case .blurred: .blurred
        }
        session.applyStyle(\.background, value)
    }

    private func rememberBackground(_ background: PolishStyle.Background) {
        switch background {
        case .solid(let color): rememberedSolid = color
        case .gradient(let index): rememberedGradient = min(max(index, 0), Gradients.all.count - 1)
        case .none, .blurred: break
        }
    }

    private func style<Value>(_ key: WritableKeyPath<PolishStyle, Value>) -> Binding<Value> {
        Binding(
            get: { session.doc.style[keyPath: key] },
            set: { session.applyStyle(key, $0, commit: beforeSlider == nil) }
        )
    }

    private func finishSlider() {
        if let beforeSlider { session.commit(beforeSlider) }
        beforeSlider = nil
    }
}
