import Foundation

struct PolishPreferences {
    let defaults: UserDefaults

    static let shared = PolishPreferences(defaults: Platform.defaults)

    var lastStyle: PolishStyle {
        get { read("polish.last") ?? PolishPreset.gradient.style }
        nonmutating set { write(newValue, key: "polish.last") }
    }

    var savedPresets: [PolishPreset] {
        get { read("polish.presets") ?? [] }
        nonmutating set { write(newValue, key: "polish.presets") }
    }

    var ink: PolishInk {
        get { read("polish.ink") ?? PolishInk() }
        nonmutating set { write(newValue, key: "polish.ink") }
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

    private func read<Value: Decodable>(_ key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private func write<Value: Encodable>(_ value: Value, key: String) {
        guard let encoded = try? JSONEncoder().encode(value) else { return }
        defaults.set(encoded, forKey: key)
    }
}
