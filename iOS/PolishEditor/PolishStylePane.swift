import SwiftUI

struct PolishStylePane: View {
    private enum Background: String, CaseIterable {
        case none = "None", solid = "Solid", gradient = "Gradient", blurred = "Blurred"
    }

    @ObservedObject var session: PolishSession
    @Environment(\.dismiss) private var dismiss
    @State private var namingPreset = false
    @State private var presetName = ""
    @State private var editingColor = false
    @State private var beforeSlider: PolishDoc?
    @State private var beforeColor: PolishDoc?
    @State private var rememberedSolid = RGBA.white
    @State private var rememberedGradient = 0

    var body: some View {
        NavigationStack {
            Form {
                presets
                background
                Section("Layout") {
                    slider("Padding", key: \.padding, range: 0...0.25)
                    slider("Corners", key: \.radius, range: 0...0.08)
                    slider("Shadow", key: \.shadow, range: 0...1)
                    Picker("Window Frame", selection: style(\.frame)) {
                        ForEach(PolishStyle.Frame.allCases, id: \.self) { frame in
                            Text(frame.rawValue.capitalized).tag(frame)
                        }
                    }
                    Picker("Size", selection: style(\.size)) {
                        ForEach(PolishStyle.Size.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                }
                Section("Export") {
                    if session.doc.style.size.pixels == nil {
                        Picker("Resolution", selection: $session.retina) {
                            Text("1×").tag(false)
                            Text("2×").tag(true)
                        }
                    }
                    LabeledContent("Output Size", value: outputSize)
                }
            }
            .navigationTitle("Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.frame(minHeight: 44)
                }
            }
            .alert("Save Preset", isPresented: $namingPreset) {
                TextField("Preset name", text: $presetName)
                Button("Cancel", role: .cancel) {}
                Button(replacingPreset ? "Update" : "Save") { session.savePreset(named: presetName) }
                    .disabled(invalidPresetName)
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
        .onAppear { rememberBackground(session.doc.style.background) }
        .onDisappear { finishSlider() }
        .onChange(of: session.doc.style.background) { _, value in rememberBackground(value) }
    }

    private var outputSize: String {
        var doc = session.doc
        doc.marks = []
        doc = session.input.original(doc)
        let scale = PolishRenderer.exportScale(for: doc.style, retina: session.retina)
        let size = PolishLayout(doc: doc, scale: scale).canvas
        guard let width = Int(exactly: size.width), let height = Int(exactly: size.height) else { return "Unavailable" }
        return "\(width) × \(height) px"
    }

    private var invalidPresetName: Bool {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || PolishPreset.builtIn.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var replacingPreset: Bool {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        return session.savedPresets.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private var presets: some View {
        Section("Presets") {
            Menu {
                ForEach(PolishPreset.builtIn) { preset in
                    Button(preset.name) { session.applyPreset(preset) }
                }
                if !session.savedPresets.isEmpty {
                    Section("Saved Presets") {
                        ForEach(session.savedPresets) { preset in
                            Button(preset.name) { session.applyPreset(preset) }
                        }
                    }
                }
            } label: {
                LabeledContent("Preset", value: matchingPreset ?? "Custom")
                    .frame(minHeight: 44)
            }
            Button {
                presetName = ""
                namingPreset = true
            } label: {
                Label("Save Current Style", systemImage: "plus").frame(minHeight: 44)
            }
            if !session.savedPresets.isEmpty {
                NavigationLink("Manage Saved Presets") {
                    List {
                        ForEach(session.savedPresets) { preset in
                            HStack {
                                Text(preset.name)
                                Spacer()
                                Button(role: .destructive) { session.removePreset(preset) } label: {
                                    Image(systemName: "trash").font(.system(size: 18)).frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Delete \(preset.name)")
                            }
                        }
                    }
                    .navigationTitle("Saved Presets")
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var matchingPreset: String? {
        (PolishPreset.builtIn + session.savedPresets).first { $0.style == session.doc.style }?.name
    }

    private var background: some View {
        Section("Background") {
            Picker("Background", selection: Binding(get: { backgroundKind }, set: chooseBackground)) {
                ForEach(Background.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
            }

            switch session.doc.style.background {
            case .solid:
                HStack(spacing: 4) {
                    solidSwatch(.white, label: "White")
                    solidSwatch(RGBA(hex: 0xF2F2F7), label: "Light Gray")
                    solidSwatch(RGBA(hex: 0x1C1C1E), label: "Dark Gray")
                    solidSwatch(.black, label: "Black")
                    Spacer(minLength: 0)
                    Button {
                        beforeColor = session.doc
                        editingColor = true
                    } label: {
                        Circle()
                            .fill(Color(uiColor: rememberedSolid.ui))
                            .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5))
                            .overlay {
                                Image(systemName: "eyedropper.halffull")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Color(uiColor: rememberedSolid.contrast.ui))
                            }
                            .frame(width: 32, height: 32)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Custom Background Color")
                }
            case .gradient:
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Gradient", value: Gradients.all[rememberedGradient].name)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
                        ForEach(Gradients.all.indices, id: \.self) { index in
                            let gradient = Gradients.all[index]
                            let color = LinearGradient(colors: gradient.colors.map { Color(uiColor: $0.ui) },
                                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            swatch(color, selected: rememberedGradient == index, label: gradient.name) {
                                session.applyStyle(\.background, .gradient(index))
                            }
                        }
                    }
                }
            case .none, .blurred:
                EmptyView()
            }
        }
    }

    private func solidSwatch(_ color: RGBA, label: String) -> some View {
        swatch(Color(uiColor: color.ui), selected: rememberedSolid == color, label: label) {
            session.applyStyle(\.background, .solid(color))
        }
    }

    private func swatch<Fill: ShapeStyle>(_ fill: Fill, selected: Bool, label: String,
                                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle().fill(fill)
                .overlay(Circle().strokeBorder(.secondary, lineWidth: 0.5))
                .overlay {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 21, height: 21)
                            .background(.regularMaterial, in: Circle())
                    }
                }
                .frame(width: 32, height: 32)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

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
        Binding(get: { session.doc.style[keyPath: key] }, set: { session.applyStyle(key, $0, commit: beforeSlider == nil) })
    }

    private func slider(_ title: String, key: WritableKeyPath<PolishStyle, CGFloat>,
                        range: ClosedRange<CGFloat>) -> some View {
        let value = Double(session.doc.style[keyPath: key]).formatted(.percent.precision(.fractionLength(0)))
        return VStack(alignment: .leading) {
            LabeledContent(title, value: value)
                .accessibilityHidden(true)
            Slider(value: style(key), in: range) { Text(title) } onEditingChanged: { editing in
                if editing {
                    beforeSlider = session.doc
                } else {
                    finishSlider()
                }
            }
            .accessibilityValue(value)
            .frame(minHeight: 44)
        }
    }

    private func finishSlider() {
        if let beforeSlider { session.commit(beforeSlider) }
        beforeSlider = nil
    }
}
