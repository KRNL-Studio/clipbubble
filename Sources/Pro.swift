import AppKit
import Foundation
import Security

/// ClipBubble Pro for desktop: one purchase through Dodo Payments, unlocked here with its license key.
/// Free shows the last 24 hours and links one other device. Pro shows everything kept and links any number.

// MARK: - Store settings

/// Everything about the store in one place.
enum ProConfig {
    static let price = "$5"
    /// Dodo's public license endpoints. They need no API key, so none ships in the app.
    /// Test-mode keys work against https://test.dodopayments.com instead.
    static let apiBase = URL(string: "https://live.dodopayments.com")!
    static let checkout = URL(string: "https://clipbubble.krnl.studio/#pricing")!
    static let productID = "pdt_0NuZLQFARjCtfJBiEoBBY"
    /// How long a license request may take before it counts as offline.
    static let timeout: TimeInterval = 15
    /// How often a key is checked again in the background.
    static let revalidateEvery: TimeInterval = 24 * 3600
}

// MARK: - Tier

/// What free and Pro allow. Read from any thread: pairing and sync ask from their own queues.
enum Tier {
    static let freeHours: Double = 24
    static let freeDevices = 1

    private static let lock = NSLock()
    private static var pro = false

    static var isPro: Bool { lock.withLock { pro } }
    static func set(_ on: Bool) { lock.withLock { pro = on } }

    /// How far back the history reaches: nil is everything kept.
    static var sinceHours: Double? { isPro ? nil : freeHours }

    /// Linking `device` is fine on Pro, when it's already linked (linking it again), or while under the free limit.
    static func canLink(_ device: String, linked: Set<String>, pro: Bool) -> Bool {
        pro || linked.contains(device) || linked.count < freeDevices
    }

    static func historyHours(_ requested: Double? = nil) -> Double {
        let allowed = sinceHours ?? DB.retention / 3600
        guard let requested, requested.isFinite, requested > 0 else { return allowed }
        return min(allowed, requested)
    }

    static func mayLink(_ device: String) -> Bool { canLink(device, linked: LinkedDevices.current(), pro: isPro) }

    /// For a link whose device isn't known until it's made.
    static var mayLinkAnother: Bool { isPro || LinkedDevices.current().count < freeDevices }

    /// `-pro YES` or `-pro NO` at launch, or CLIPBUBBLE_PRO=1 or 0, for trying both tiers. Forcing Pro works only in
    /// builds compiled with CLIPBUBBLE_DEV; forcing free works everywhere.
    static func override(arguments: [String: Any], environment: [String: String], development: Bool) -> Bool? {
        var forced: Bool?
        if let value = environment["CLIPBUBBLE_PRO"]?.lowercased() {
            forced = ["1", "yes", "true", "pro"].contains(value) ? true : ["0", "no", "false", "free"].contains(value) ? false : nil
        }
        if forced == nil, let value = arguments["pro"] {
            forced = (value as? Bool) ?? ((value as? String).map { ["1", "yes", "true"].contains($0.lowercased()) })
        }
        return forced == true && !development ? nil : forced
    }

    static var isDevelopmentBuild: Bool {
        #if CLIPBUBBLE_DEV
        return true
        #else
        return false
        #endif
    }

    /// What a refused link tells the other device.
    static func limitMessage(_ here: String) -> String {
        "\(here) already has a linked device. Manage its links in ClipBubble settings on that computer."
    }
}

/// Every device this computer is linked with, one entry each, however it was linked: Direct Sync, a computer added
/// over SSH, a host from ~/.ssh/config that's switched on, or a phone or computer that linked to this Mac over SSH.
enum LinkedDevices {
    static func current() -> Set<String> {
        collect(direct: DirectPeers.all.map(\.id), peers: Peers.all.map(\.alias), hosts: SyncEngine.enabledHosts,
                keys: AuthorizedKeys.phones().map(\.key))
    }

    static func collect(direct: [String], peers: [String], hosts: [String], keys: [String]) -> Set<String> {
        var out = Set(direct.map { Self.direct($0) })
        out.formUnion(peers.map { Self.ssh($0) })
        out.formUnion(hosts.filter { !DirectPeers.isDirect($0) }.map { Self.ssh($0) })
        out.formUnion(keys.map { Self.key($0) })
        return out
    }

    static func direct(_ id: String) -> String { "direct:" + id.lowercased() }
    static func ssh(_ alias: String) -> String { "ssh:" + alias }
    /// A key line ("ssh-ed25519 AAAA…") or just its base64 part.
    static func key(_ key: String) -> String { "key:" + (key.split(separator: " ").last.map(String.init) ?? key) }
}

// MARK: - What's saved

/// An activation saved for this computer only.
struct ProRecord: Codable, Equatable {
    var key: String?
    /// Dodo's id for this computer's activation (lki_…), needed to check or deactivate it.
    var instance: String?
    /// Dodo's last answer for this key on this computer.
    var valid = false
    /// When Dodo last answered.
    var checked: Double?
    /// When this computer last asked, answered or not.
    var attempted: Double?

    var licensed: Bool { key != nil && instance != nil && valid }

    /// Checked on launch, then once a day. An unanswered try waits an hour before the next.
    func due(at now: Date) -> Bool {
        guard key != nil, instance != nil else { return false }
        let now = now.timeIntervalSince1970
        if let attempted, now - attempted < 3600 { return false }
        return checked.map { now - $0 >= ProConfig.revalidateEvery } ?? true
    }
}

protocol ProVault: AnyObject {
    func read() -> ProRecord?
    @discardableResult func write(_ record: ProRecord) -> Bool
}

final class MemoryVault: ProVault {
    var record: ProRecord?
    init(_ record: ProRecord? = nil) { self.record = record }
    func read() -> ProRecord? { record }
    func write(_ record: ProRecord) -> Bool { self.record = record; return true }
}

/// One Keychain item. Builds without a provisioned App ID use the login Keychain, without ever showing a prompt.
final class KeychainVault: ProVault {
    private let service = "studio.krnl.clipbubble.pro"
    private let account: String

    /// A second instance (CLIPBUBBLE_HOME) keeps its own record.
    init(home: String? = ProcessInfo.processInfo.environment["CLIPBUBBLE_HOME"]) {
        account = home.map { "license-" + sha($0).prefix(12) } ?? "license"
    }

    private func query(_ dataProtection: Bool) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: dataProtection]
    }

    func read() -> ProRecord? {
        for dataProtection in [true, false] {
            var q = query(dataProtection)
            q[kSecReturnData as String] = true
            q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUISkip
            var result: CFTypeRef?
            let status = Self.quietly { SecItemCopyMatching(q as CFDictionary, &result) }
            if status == errSecSuccess, let data = result as? Data { return try? JSONDecoder().decode(ProRecord.self, from: data) }
        }
        return nil
    }

    func write(_ record: ProRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        for dataProtection in [true, false] {
            let q = query(dataProtection)
            var status = Self.quietly { SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) }
            if status == errSecItemNotFound {
                var item = q
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                item[kSecAttrLabel as String] = "ClipBubble Pro"
                status = Self.quietly { SecItemAdd(item as CFDictionary, nil) }
            }
            if status == errSecSuccess { return true }
            if status != errSecMissingEntitlement { break }
        }
        return false
    }

    /// The login Keychain asks before an app it doesn't recognize (a rebuilt one) reads an item. Fail instead: the
    /// record is read again on the next launch, and nothing is taken away meanwhile.
    private static func quietly(_ action: () -> OSStatus) -> OSStatus {
        guard let framework = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return action() }
        defer { dlclose(framework) }
        guard let get = dlsym(framework, "SecKeychainGetUserInteractionAllowed"),
              let set = dlsym(framework, "SecKeychainSetUserInteractionAllowed") else { return action() }
        let getInteraction = unsafeBitCast(get, to: (@convention(c) (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus).self)
        let setInteraction = unsafeBitCast(set, to: (@convention(c) (Bool) -> OSStatus).self)
        var previous = DarwinBoolean(false)
        guard getInteraction(&previous) == errSecSuccess, previous.boolValue, setInteraction(false) == errSecSuccess else { return action() }
        defer { _ = setInteraction(true) }
        return action()
    }
}

// MARK: - Dodo license keys

/// Sends one JSON request. Tests swap in their own.
protocol LicenseHTTP {
    func post(_ url: URL, _ body: [String: String]) async throws -> (status: Int, data: Data)
}

struct URLSessionLicenseHTTP: LicenseHTTP {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = ProConfig.timeout
        c.timeoutIntervalForResource = ProConfig.timeout + 5
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    func post(_ url: URL, _ body: [String: String]) async throws -> (status: Int, data: Data) {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: ProConfig.timeout)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await Self.session.data(for: r)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

/// What Dodo said. "Offline" covers timeouts, server errors and anything else that isn't an answer about the key.
enum LicenseAnswer: Equatable {
    case activated(instance: String)
    case valid
    case invalid
    case deactivated
    case refused(String)
    case offline
}

enum LicenseAPI {
    static func activate(key: String, name: String, base: URL = ProConfig.apiBase, http: LicenseHTTP) async -> LicenseAnswer {
        guard let reply = await send(http, base, "licenses/activate", ["license_key": key, "name": name]) else { return .offline }
        let (status, data) = reply
        switch status {
        case 200, 201:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let id = json?["id"] as? String, !id.isEmpty else { return .offline }
            guard let product = json?["product"] as? [String: Any],
                  product["product_id"] as? String == ProConfig.productID else {
                // An unrelated Dodo key must not grant Pro or consume an activation.
                _ = await deactivate(key: key, instance: id, base: base, http: http)
                return .refused("Use the license key from your ClipBubble Pro receipt.")
            }
            return .activated(instance: id)
        case 403: return .refused("This license key isn't active. If you just bought it, wait a minute and try again.")
        case 404: return .refused("That license key wasn't found. Check it against the one in your receipt email.")
        case 422: return .refused("This key couldn't be activated. Check your ClipBubble Pro receipt and try again.")
        default: return .offline
        }
    }

    /// Only a clear answer about the key changes anything: valid, not valid, or no such key.
    static func validate(key: String, instance: String, base: URL = ProConfig.apiBase, http: LicenseHTTP) async -> LicenseAnswer {
        guard let reply = await send(http, base, "licenses/validate",
                                     ["license_key": key, "license_key_instance_id": instance]) else { return .offline }
        let (status, data) = reply
        switch status {
        case 200:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let valid = json?["valid"] as? Bool else { return .offline }
            return valid ? .valid : .invalid
        case 403, 404: return .invalid
        default: return .offline
        }
    }

    /// 403 and 404 mean this activation is already gone, which is what was wanted.
    static func deactivate(key: String, instance: String, base: URL = ProConfig.apiBase, http: LicenseHTTP) async -> LicenseAnswer {
        guard let reply = await send(http, base, "licenses/deactivate",
                                     ["license_key": key, "license_key_instance_id": instance]) else { return .offline }
        switch reply.0 {
        case 200...299, 403, 404: return .deactivated
        default: return .offline
        }
    }

    private static func send(_ http: LicenseHTTP, _ base: URL, _ path: String, _ body: [String: String]) async -> (Int, Data)? {
        guard let r = try? await http.post(base.appendingPathComponent(path), body) else { return nil }
        return (r.status, r.data)
    }

    /// Keys pasted from an email often carry spaces or a line break.
    static func clean(_ typed: String) -> String {
        typed.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
    }
}

extension ProRecord {
    /// The state machine: what each answer does to what's saved. Being offline never takes Pro away.
    func applying(_ answer: LicenseAnswer, key typed: String? = nil, at now: Date) -> ProRecord {
        var r = self
        let t = now.timeIntervalSince1970
        switch answer {
        case .activated(let instance):
            r.key = typed ?? key
            r.instance = instance
            r.valid = true
            r.checked = t
            r.attempted = t
        case .valid:
            r.valid = true
            r.checked = t
            r.attempted = t
        case .invalid:
            r.valid = false
            r.checked = t
            r.attempted = t
        case .deactivated:
            r.key = nil
            r.instance = nil
            r.valid = false
            r.checked = nil
            r.attempted = nil
        case .refused:
            break
        case .offline:
            r.attempted = t
        }
        return r
    }
}

// MARK: - The app's Pro state

/// Keeps this Mac’s activation current and notifies the UI when access changes.
final class ProStore: ObservableObject {
    static let shared = ProStore(vault: KeychainVault(), http: URLSessionLicenseHTTP(), forced: Tier.override(
        arguments: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain),
        environment: ProcessInfo.processInfo.environment, development: Tier.isDevelopmentBuild))

    @Published private(set) var record: ProRecord
    @Published private(set) var isPro = false
    @Published private(set) var busy = false
    /// The last thing to tell the person, after a button.
    @Published var note: String?

    let vault: ProVault
    let http: LicenseHTTP
    var base = ProConfig.apiBase
    var now: () -> Date = Date.init
    var computerName: () -> String = { Platform.deviceName }
    let forced: Bool?
    /// Main thread: Pro turned on or off.
    var onChange: [() -> Void] = []
    private var timer: Timer?
    private var started = false
    private var validating = false

    init(vault: ProVault, http: LicenseHTTP, forced: Bool? = nil) {
        self.vault = vault
        self.http = http
        self.forced = forced
        record = vault.read() ?? ProRecord()
    }

    func bootstrap() { publish() }

    /// Checks the key now, then once a day while the app runs.
    func start() {
        guard !started else { return }
        started = true
        validate(force: false)
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.validate(force: false) }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func validate(force: Bool, done: @escaping () -> Void = {}) {
        guard !validating, !busy, let key = record.key, let instance = record.instance,
              force || record.due(at: now()) else { return done() }
        validating = true
        if force { busy = true }
        let (http, base) = (http, base)
        Task { @MainActor in
            let answer = await LicenseAPI.validate(key: key, instance: instance, base: base, http: http)
            self.validating = false
            if force { self.busy = false }
            guard self.record.key == key, self.record.instance == instance else { return done() }
            self.apply(answer, key: nil)
            done()
        }
    }

    /// Restore / check again: asks Dodo about the saved key and says what it found.
    func recheck() {
        guard record.key != nil else { note = "Enter your license key above, then choose Activate."; return }
        guard !busy else { return }
        guard !validating else { note = "Checking your license…"; return }
        note = nil
        validate(force: true) { [weak self] in
            guard let self else { return }
            if self.record.attempted != self.record.checked { self.note = "Couldn't reach the license server. Your access is unchanged. ClipBubble will check again later." }
            else { self.note = self.record.valid ? "Your license is active on this computer." : "This license key is no longer active on this computer." }
        }
    }

    func activate(_ typed: String, done: @escaping (Bool) -> Void = { _ in }) {
        guard !busy, !record.licensed else { return done(false) }
        let key = LicenseAPI.clean(typed)
        guard !key.isEmpty else { note = "Paste the license key from your receipt email."; return done(false) }
        busy = true
        note = nil
        let (http, base, name) = (http, base, computerName())
        Task { @MainActor in
            let answer = await LicenseAPI.activate(key: key, name: name, base: base, http: http)
            if case .activated(let instance) = answer, !self.apply(answer, key: key) {
                // Release this instance if it can't be kept locally. Never report an unsaved key as active.
                _ = await LicenseAPI.deactivate(key: key, instance: instance, base: base, http: http)
                self.busy = false
                self.note = "Couldn’t save the license in Keychain. Unlock your keychain and try again."
                return done(false)
            }
            self.busy = false
            switch answer {
            case .activated:
                self.note = "Pro is on. Thank you for supporting ClipBubble!"
            case .refused(let why): self.note = why
            default: self.note = "Couldn't reach the license server. Check your connection and try again."
            }
            done(answer.isActivated)
        }
    }

    /// Removes this computer's activation without affecting the others.
    func deactivate() {
        guard !busy, let key = record.key, let instance = record.instance else { return }
        busy = true
        note = nil
        let (http, base) = (http, base)
        Task { @MainActor in
            let answer = await LicenseAPI.deactivate(key: key, instance: instance, base: base, http: http)
            self.busy = false
            guard self.apply(answer, key: nil) else {
                self.note = "Couldn’t update the saved license. Unlock your keychain and try again."
                return
            }
            self.note = answer == .deactivated ? "Deactivated on this computer. Your other devices are unchanged."
                : "Couldn't reach the license server, so the key is still active here. Try again in a moment."
        }
    }

    @discardableResult
    func apply(_ answer: LicenseAnswer, key: String?) -> Bool {
        let next = record.applying(answer, key: key, at: now())
        guard next != record else { return true }
        let saved = vault.write(next)
        if !saved, answer.isActivated { return false }
        record = next
        publish()
        return saved
    }

    private func publish() {
        let on = forced ?? record.licensed
        let changed = on != isPro
        Tier.set(on)
        if changed {
            isPro = on
            onChange.forEach { $0() }
        }
    }

}

private extension LicenseAnswer {
    var isActivated: Bool { if case .activated = self { return true } else { return false } }
}

// MARK: - Launch

enum ProLaunch {
    /// Called from main.swift before the app (or `--pair`) starts: settles the tier and installs the link gates.
    static func install(gui: Bool) {
        let store = ProStore.shared
        store.bootstrap()
        // Direct Sync's server and the SSH pairing listener ask before saving a device they haven't linked.
        DirectPeers.mayLink = { Tier.mayLink(LinkedDevices.direct($0)) }
        PairingServer.mayLink = { Tier.mayLink(LinkedDevices.key($0)) }
        PairingServer.limitMessage = { Tier.limitMessage(SyncEngine.shared.name) }
        guard gui else { return }
        let updateLinks = { SyncEngine.shared.setSinglePeer(!Tier.isPro) }
        store.onChange.append(updateLinks)
        updateLinks()
        DispatchQueue.main.async { store.start() }
    }
}
