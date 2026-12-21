import Foundation

/// Polish settings, in the App Group's defaults so the app, the Polish action and the shortcut share them.
/// Everything read back is checked: a value written by an older build or edited by hand can't break the editor.
struct PolishPreferences {
    let defaults: UserDefaults

    /// Longest preset name kept, in characters.
    static let maxPresetNameLength = 60
    /// Most saved presets kept; the oldest go first.
    static let maxSavedPresets = 50

    var lastStyle: PolishStyle {
        get { (read("polish.last") as PolishStyle?)?.sanitized ?? PolishPreset.match.style }
        nonmutating set { write(newValue.sanitized, key: "polish.last") }
    }

    var savedPresets: [PolishPreset] {
        get { Self.clean(read("polish.presets") ?? []) }
        nonmutating set { write(Self.clean(newValue), key: "polish.presets") }
    }

    var ink: PolishInk {
        get { (read("polish.ink") as PolishInk?)?.sanitized ?? PolishInk() }
        nonmutating set { write(newValue.sanitized, key: "polish.ink") }
    }

    var retina: Bool {
        get { !defaults.bool(forKey: "polish.export1x") }
        nonmutating set { defaults.set(!newValue, forKey: "polish.export1x") }
    }

    var sensitiveKinds: Set<Redactor.Kind> {
        get {
            guard let saved = defaults.stringArray(forKey: "polish.sensitiveKinds") else { return Set(Redactor.Kind.allCases) }
            return Set(saved.compactMap(Redactor.Kind.init(rawValue:)))
        }
        nonmutating set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: "polish.sensitiveKinds") }
    }

    var hideFaces: Bool {
        get { defaults.bool(forKey: "polish.hideFaces") }
        nonmutating set { defaults.set(newValue, forKey: "polish.hideFaces") }
    }

    /// The name a preset is saved under, or nil when it can't be one: empty, or a built-in preset's name.
    static func presetName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep one line, and stop at a whole character.
        let name = String(trimmed.split(whereSeparator: \.isNewline).first ?? "").prefix(maxPresetNameLength)
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty,
              !PolishPreset.builtIn.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        return name
    }

    /// Valid names only, one preset per name (the later one wins, in its place), and at most `maxSavedPresets`.
    /// One saved before a built-in look took its name keeps its style under a new one.
    static func clean(_ presets: [PolishPreset]) -> [PolishPreset] {
        var out: [PolishPreset] = []
        for preset in PolishPreset.besideBuiltIn(presets) {
            guard let name = presetName(preset.name) else { continue }
            out.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            out.append(PolishPreset(name: name, style: preset.style.sanitized))
        }
        return Array(out.suffix(maxSavedPresets))
    }

    private func read<Value: Decodable>(_ key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private func write<Value: Encodable>(_ value: Value, key: String) {
        guard let encoded = try? JSONEncoder().encode(value) else { return }
        defaults.set(encoded, forKey: key)
    }
}
