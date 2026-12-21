import SwiftUI

struct PolishStylePane: View {
    @ObservedObject var session: PolishSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var managingPresets = false
    @State private var editingColor = false
    @State private var beforeSlider: PolishDoc?
    @State private var beforeColor: PolishDoc?

    private var motion: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.16)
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
            .background(Brand.background.ignoresSafeArea())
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
                    get: { customColor ?? session.pictureColors.colors[2] },
                    set: { session.choose(.custom($0.alpha(1)), commit: false) }
                )) { editingColor = false }
            }
        }

        .tint(Brand.tint)
        .onDisappear { finishSlider() }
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
                    .font(.label(17, relativeTo: .headline))
                Text(matchingPreset ?? "Custom")
                    .font(.label(12, relativeTo: .caption))
                    .lineLimit(1)
                    .foregroundStyle(matchingPreset == nil ? .secondary : K.ink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        matchingPreset == nil ? Brand.wash : K.pearl,
                        in: Capsule()
                    )
                Spacer()
                if !session.savedPresets.isEmpty {
                    Button {
                        PolishHaptics.selection()
                        withAnimation(motion) { managingPresets.toggle() }
                    } label: {
                        Text(managingPresets ? "Done" : "Edit")
                            .font(.label(12, relativeTo: .caption))
                            .foregroundStyle(managingPresets ? K.ink : Brand.tint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                managingPresets ? K.pearl : Brand.wash,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(PolishPressStyle())
                }
                Button {
                    PolishHaptics.light()
                    presetName = ""
                    namingPreset = true
                } label: {
                    Label("Save", systemImage: "plus")
                        .font(.label(12, relativeTo: .caption))
                        .foregroundStyle(Brand.tint)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Brand.wash, in: Capsule())
                }
                .buttonStyle(PolishPressStyle())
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
                                    selected ? Brand.tint : Brand.hairline,
                                    lineWidth: selected ? 2.5 : 1
                                )
                        )
                        .overlay(alignment: .bottomTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(Brand.tint, Color.white)
                                    .offset(x: -5, y: -5)
                                    .transition(.opacity)
                            }
                        }

                    Text(preset.name)
                        .font(.caption.weight(selected ? .bold : .semibold))
                        .foregroundStyle(selected ? Brand.tint : .primary)
                        .lineLimit(1)
                        .frame(width: 76)
                }
            }
            .buttonStyle(PolishPressStyle())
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
                        .foregroundStyle(Color.white, Brand.danger)
                        .background(Circle().fill(Color.white).padding(3))
                }
                .offset(x: 5, y: -5)
                .buttonStyle(PolishPressStyle())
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
                    .fill(Brand.wash.opacity(0.65))
                    .frame(width: 76, height: 58)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(Brand.tint.opacity(0.4), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    )
                    .overlay {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(Brand.tint)
                    }
                Text("Save New")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 76)
            }
        }
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel("Save Current Style")
    }

    private func presetThumbnail(_ style: PolishStyle) -> some View {
        let inset: CGFloat = style.background == .none && style.padding == 0
            ? 0
            : max(5, min(14, style.padding * 95))
        let corner: CGFloat = style.background == .none && style.padding == 0
            ? 0
            : max(3, min(10, style.radius * 260))
        let rim: CGFloat = style.frame == .glass ? 4 : 0
        // A picture that runs off an edge is moved past it, far enough to hide the corners there.
        let away = CGSize(width: CGFloat(style.place.x) * (inset + corner), height: CGFloat(style.place.y) * (inset + corner))

        return ZStack {
            presetBackdrop(style.background)

            VStack(spacing: 0) {
                if style.frame.hasBar {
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
                        .fill(style.frame == .dark ? Color.white.opacity(0.24) : Brand.tint.opacity(0.25))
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
            .background {
                if rim > 0 {
                    RoundedRectangle(cornerRadius: corner + rim, style: .continuous)
                        .fill(.white.opacity(0.26))
                        .strokeBorder(.white.opacity(0.42), lineWidth: 0.75)
                        .padding(-rim)
                }
            }
            .padding(inset + (rim > 0 ? 1 : 0))
            .offset(away)
        }
    }

    @ViewBuilder
    private func presetBackdrop(_ background: PolishStyle.Background) -> some View {
        switch background {
        case .none:
            Brand.wash
        case .solid(let rgba):
            Color(uiColor: rgba.ui)
        case .gradient(let index):
            let clamped = min(max(index, 0), Gradients.all.count - 1)
            LinearGradient(
                colors: Gradients.all[clamped].colors.map { Color(uiColor: $0.ui) },
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .scene(let scene):
            painting(scene, height: 58)
        case .blurred:
            // A control never shows the private original, even as a thumbnail. Its colors are enough.
            painting(Backdrop(.glow, .picture), height: 58)
        case .photo:
            Color(white: 0.16)
        }
    }

    /// A painted background at button size.
    @ViewBuilder
    private func painting(_ scene: Backdrop, height: CGFloat) -> some View {
        if let image = scene.tile(picture: session.pictureColors, size: CGSize(width: 180, height: (height * 2.4).rounded())) {
            Color.clear.overlay(Image(decorative: image, scale: 2).resizable().scaledToFill()).clipped()
        }
    }

    // MARK: Background Studio Card

    private static let grounds = PolishStyle.Ground.all.filter { $0 != .photo }

    private var backgroundCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Background")
                .font(.label(17, relativeTo: .headline))

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 12) {
                ForEach(Self.grounds, id: \.self) { ground in
                    let selected = session.doc.style.ground == ground
                    choiceTile(ground == .blurred ? "Blurred" : ground.title, selected: selected) {
                        PolishHaptics.selection()
                        withAnimation(motion) { session.choose(ground) }
                    } content: {
                        groundPreview(ground)
                    }
                }
                choiceTile("Shuffle", selected: false) {
                    PolishHaptics.light()
                    session.shuffle()
                } content: {
                    Brand.wash.overlay {
                        Image(systemName: "shuffle")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Brand.tint)
                    }
                }
                .disabled(session.doc.style.shuffled == nil)
                .opacity(session.doc.style.shuffled == nil ? 0.4 : 1)
                .accessibilityHint("Arranges this background differently")
            }

            switch session.doc.style.ground {
            case .scene(let kind):
                Divider().overlay(Brand.hairline)
                HStack {
                    Text("Colors")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(tintName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
                colorGrid
                if kind != .plain {
                    styleSlider("Grain", symbol: "circle.dotted", key: \.grain, range: 0...1)
                }
            case .blurred:
                Divider().overlay(Brand.hairline)
                styleSlider("Blur", symbol: "drop.halffull", key: \.soft, range: 0...1)
            case .some(.none), .photo, nil:
                EmptyView()
            }
        }
        .polishStudioCard()
    }

    private func choiceTile(_ title: String, selected: Bool, action: @escaping () -> Void,
                            @ViewBuilder content: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button(action: action) {
            VStack(spacing: 6) {
                content()
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? Brand.tint : Brand.hairline, lineWidth: selected ? 2.5 : 1))
                Text(title)
                    .font(selected ? .label(11, relativeTo: .caption2) : .read(11, relativeTo: .caption2))
                    .foregroundStyle(selected ? Brand.tint : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// What a background looks like in the colors that are on.
    @ViewBuilder
    private func groundPreview(_ ground: PolishStyle.Ground) -> some View {
        switch ground {
        case .none, .photo:
            Brand.wash.overlay {
                Image(systemName: "circle.slash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        case .scene(let kind):
            painting(Backdrop(kind, session.tint, seed: seed(of: kind)), height: 50)
        case .blurred:
            painting(Backdrop(.glow, .picture), height: 50).overlay {
                Image(systemName: "drop.halffull")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 2)
            }
        }
    }

    private func seed(of kind: Backdrop.Kind) -> Int {
        if case .scene(let scene) = session.doc.style.background, scene.kind == kind { return scene.seed }
        return 0
    }

    // MARK: Colors

    private var customColor: RGBA? {
        if case .custom(let color) = session.tint { return color }
        return nil
    }

    private var tintName: String {
        switch session.tint {
        case .picture: "From this screenshot"
        case .set(let name): name
        case .custom: "Your color"
        }
    }

    private var colorGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 0) {
            colorSwatch("Colors from this screenshot", session.pictureColors.colors, symbol: "photo", selected: session.tint == .picture) {
                withAnimation(motion) { session.choose(.picture) }
            }
            ForEach(ColorSet.all, id: \.name) { set in
                colorSwatch(set.name, set.colors, selected: session.tint == .set(set.name)) {
                    withAnimation(motion) { session.choose(.set(set.name)) }
                }
            }
            colorSwatch("Custom color", customColor.map { ColorSet(around: $0).colors } ?? [], symbol: "eyedropper", selected: customColor != nil) {
                beforeColor = session.doc
                editingColor = true
            }
        }
    }

    private func colorSwatch(_ name: String, _ colors: [RGBA], symbol: String? = nil, selected: Bool,
                             action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            PolishHaptics.selection()
            action()
        } label: {
            LinearGradient(colors: colors.isEmpty ? [Brand.wash] : colors.map { Color(uiColor: $0.ui) }, startPoint: .leading, endPoint: .trailing)
                .overlay {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(colors.isEmpty ? Brand.tint : .white)
                            .shadow(color: .black.opacity(colors.isEmpty ? 0 : 0.5), radius: 1.5)
                    }
                }
                .frame(height: 32)
                .clipShape(shape)
                .overlay(shape.strokeBorder(selected ? Brand.tint : Color.primary.opacity(0.14), lineWidth: selected ? 2.5 : 0.75))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Layout & Window Frame Card

    private var layoutCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Layout & Frame")
                .font(.label(17, relativeTo: .headline))

            styleSlider("Padding", symbol: "arrow.up.left.and.arrow.down.right", key: \.padding, range: 0...0.25)
            styleSlider("Inset", symbol: "square.inset.filled", key: \.inset, range: 0...0.1)
            styleSlider("Corners", symbol: "square.on.square.intersection.dashed", key: \.radius, range: 0...0.08)
            styleSlider("Shadow", symbol: "shadow", key: \.shadow, range: 0...1)

            Divider().overlay(Brand.hairline)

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

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Position")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(session.doc.style.place.title)
                        .font(.read(13, relativeTo: .footnote))
                }
                Spacer(minLength: 0)
                placePad
            }
        }
        .polishStudioCard()
    }

    /// Nine spots for the picture: the middle, or run into an edge or a corner.
    private var placePad: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 0), count: 3), spacing: 0) {
            ForEach(PolishStyle.Place.allCases, id: \.self) { spot in
                let selected = session.doc.style.place == spot
                Button {
                    PolishHaptics.selection()
                    withAnimation(motion) { session.applyStyle(\.place, spot) }
                } label: {
                    RoundedRectangle(cornerRadius: selected ? 4 : 3, style: .continuous)
                        .fill(selected ? Brand.tint : Color.primary.opacity(0.2))
                        .frame(width: selected ? 24 : 12, height: selected ? 17 : 8)
                        .frame(width: 44, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PolishPressStyle())
                .accessibilityLabel(spot.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(width: 132)
        .background(Brand.wash, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                        .background {
                            if frame == .glass {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(Color.primary.opacity(0.18))
                                    .strokeBorder(Color.primary.opacity(0.3), lineWidth: 0.75)
                                    .padding(-4)
                            }
                        }

                    if frame.hasBar {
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
                    .font(.label(12, relativeTo: .caption))
                    .foregroundStyle(selected ? K.ink : .primary)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                selected ? K.pearl : Brand.wash,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? Brand.tint.opacity(0.6) : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(PolishPressStyle())
        .accessibilityLabel(frame.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func styleSlider(_ title: String, symbol: String, key: WritableKeyPath<PolishStyle, CGFloat>,
                             range: ClosedRange<CGFloat>) -> some View {
        let value = Double(session.doc.style[keyPath: key]).formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.label(12, relativeTo: .caption))
                    .foregroundStyle(Brand.tint)
                    .frame(width: 18)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(value)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Brand.wash, in: Capsule())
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
                    .font(.label(17, relativeTo: .headline))
                Spacer()
                Text(outputSize)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(K.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(K.pearl, in: Capsule())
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
                                    .font(.label(11, relativeTo: .caption2))
                                Text(option.title)
                                    .font(.label(12, relativeTo: .caption))
                            }
                            .foregroundStyle(selected ? K.ink : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                selected ? K.pearl : Brand.wash,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(PolishPressStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.vertical, 2)
            }

            if session.doc.style.size.pixels == nil {
                Divider().overlay(Brand.hairline)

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
        case .portrait: "rectangle.ratio.3.to.4"
        case .tall: "rectangle.portrait"
        case .x: "bubble.left.and.text.bubble.right"
        case .linkedin: "briefcase"
        }
    }

    // MARK: State Helpers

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
