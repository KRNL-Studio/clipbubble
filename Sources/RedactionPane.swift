import SwiftUI

/// Manual tools are always at the top. Optional automatic scanning never runs on entry.
struct RedactionPane: View {
    @ObservedObject var model: PolishModel
    @AppStorage(ClipAppearance.key) private var look = ClipAppearance.mixed
    @State private var expanded = false

    private var selected: Mark? { model.selected.flatMap { $0.kind == .redact ? $0 : nil } }
    private var active: Mark.Redaction { selected?.redaction ?? model.ink.redaction }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                mode("Click", .pick, "cursorarrow")
                mode("Draw", .redact, "rectangle.dashed")
                mode("Edit", .select, "arrow.up.and.down.and.arrow.left.and.right")
            }
            if model.tool == .pick {
                Picker("Target", selection: $model.scope) {
                    ForEach(RedactScope.allCases, id: \.self) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }.pickerStyle(.segmented).labelsHidden()
            }
            Text(hint).font(.read(12.5)).lineSpacing(2).foregroundStyle(look.muted)
                .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 8) {
            heading(selected == nil ? "Next cover" : "Selected cover")
            CoverChoices(current: active) { mode in
                model.style("redaction", ink: { $0.redaction = mode }, mark: { $0.redaction = mode })
            }
            if selected != nil {
                Button(role: .destructive) { model.deleteSelection() } label: {
                    Label("Remove cover", systemImage: "trash")
                }.buttonStyle(ClipButton()).controlSize(.small)
            }
            if model.doc.effectCount > 0 {
                EffectNotice(count: model.doc.effectCount, replace: model.useInkForEffects)
            }
        }

        DisclosureGroup("Find sensitive details", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Redactor.Kind.allCases, id: \.self) { k in
                    Toggle(k.title, isOn: Binding(get: { model.redactKinds.contains(k) }, set: {
                        if $0 { model.redactKinds.insert(k) } else { model.redactKinds.remove(k) }
                    }))
                }
                Toggle("Faces", isOn: $model.redactFaces)
                HStack {
                    Button("Find and hide") { model.autoRedact() }
                        .buttonStyle(ClipButton(primary: true)).disabled(model.busy != nil || (model.redactKinds.isEmpty && !model.redactFaces))
                        .help("Find and hide on this Mac  ⇧⌘R")
                    if model.doc.marks.contains(where: \.auto) {
                        Button("Remove auto") { model.removeAutoRedactions() }.buttonStyle(ClipButton())
                    }
                }.controlSize(.small)
                Text("Scans on this Mac. Check for missed details before you share.")
                    .font(.read(12)).foregroundStyle(look.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 7).font(.read(13))
        }
        .font(.label(13))
        .padding(.top, 2)

        if !model.covers.isEmpty {
            HStack {
                Button("Undo") { model.undo() }.buttonStyle(ClipButton()).controlSize(.small)
                    .disabled(!model.history.canUndo).help("Undo  ⌘Z")
                Spacer()
                Button(model.tool == .pick ? "Review image" : "Pick more") {
                    model.selection = nil
                    model.tool = model.tool == .pick ? .select : .pick
                }.buttonStyle(ClipButton()).controlSize(.small)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased()).font(.fact(11)).tracking(0.55).foregroundStyle(look.muted)
    }

    private var hint: String {
        switch model.tool {
        case .pick:
            if model.findingElements { return "Finding text, images and faces. Draw is available now." }
            guard let elements = model.elements else { return "Scan unavailable. Choose Draw to cover any area." }
            guard !elements.isEmpty else { return "No matches here. Choose Draw to cover any area." }
            let target = model.scope == .items ? "a line, face or image" : model.scope == .words ? "a word" : "a face or image"
            return "Click \(target) to hide it. Click again to reveal it. Drag across several to cover them together."
        case .redact: return "Drag a box over any area. Use the corner handles to adjust the edges."
        default: return "Select a cover to move, resize or remove it. Press ⌘Z to undo."
        }
    }

    private func mode(_ title: String, _ tool: PolishTool, _ symbol: String) -> some View {
        let on = model.tool == tool
        return Button {
            model.selection = nil
            if tool == .pick { model.beginRedacting() } else { model.tool = tool }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11))
                Text(title).font(.label(12.5))
            }
            .frame(maxWidth: .infinity, minHeight: 33)
            .foregroundStyle(on ? look.selectedText : look.text)
            .background(on ? look.selection : look.text.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            .help("\(title)  \(tool.key.uppercased())")
    }
}
