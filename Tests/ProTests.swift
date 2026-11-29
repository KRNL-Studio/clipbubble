import Foundation
import Network

/// Dodo's license endpoints, played by the test: each path answers with a status and a body, or the network fails.
private final class MockLicenseHTTP: LicenseHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: (Int, String)] = [:]
    private var down = false
    private(set) var calls: [(path: String, body: [String: String])] = []

    func answer(_ path: String, _ status: Int, _ body: String = "{}") { lock.withLock { replies[path] = (status, body) } }
    func offline(_ on: Bool) { lock.withLock { down = on } }
    var last: (path: String, body: [String: String])? { lock.withLock { calls.last } }

    func post(_ url: URL, _ body: [String: String]) async throws -> (status: Int, data: Data) {
        let (reply, down) = lock.withLock { () -> ((Int, String)?, Bool) in
            calls.append((url.path, body))
            return (replies[url.lastPathComponent], self.down)
        }
        if down { throw URLError(.notConnectedToInternet) }
        let (status, text) = reply ?? (500, "")
        return (status, Data(text.utf8))
    }
}

/// Settings that live only in this object, so nothing reaches cfprefsd.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
}

private final class ProBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? { lock.withLock { stored } }
    func set(_ v: T) { lock.withLock { stored = v } }
}

/// Runs an async call to the end from the test's main thread, which keeps the run loop going for main-actor work.
private func proWait<T>(_ body: @escaping () async -> T) -> T? {
    let box = ProBox<T>()
    Task { box.set(await body()) }
    let end = Date().addingTimeInterval(8)
    while box.value == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return box.value
}

private func proUntil(_ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(8)
    while !cond(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return cond()
}

/// ClipBubble Pro: the tiers, early supporters, the license state machine against a mocked Dodo, the device limit and
/// the history the free tier hides.
func proTests() {
    let wasPro = Tier.isPro
    defer { Tier.set(wasPro) }
    tierTests()
    grandfatherTests()
    licenseAPITests()
    licenseStoreTests()
    deviceLimitTests()
    hiddenHistoryTests()
}

private func tierTests() {
    check(Tier.resolve(override: nil, earlySupporter: false, licensed: false) == false, "a fresh install is free")
    check(Tier.resolve(override: nil, earlySupporter: true, licensed: false), "early supporters have Pro")
    check(Tier.resolve(override: nil, earlySupporter: false, licensed: true), "a working key is Pro")
    check(Tier.resolve(override: false, earlySupporter: true, licensed: true) == false, "forcing free wins")
    check(Tier.resolve(override: true, earlySupporter: false, licensed: false), "forcing Pro wins")

    Tier.set(false)
    check(Tier.sinceHours == 24, "free shows 24 hours")
    Tier.set(true)
    check(Tier.sinceHours == nil, "Pro shows everything kept")

    check(Tier.override(arguments: ["pro": true], environment: [:], development: true) == true, "-pro YES in a development build")
    check(Tier.override(arguments: ["pro": "NO"], environment: [:], development: false) == false, "-pro NO anywhere")
    check(Tier.override(arguments: ["pro": true], environment: [:], development: false) == nil, "a release ignores -pro YES")
    check(Tier.override(arguments: [:], environment: ["CLIPBUBBLE_PRO": "0"], development: false) == false, "CLIPBUBBLE_PRO=0")
    check(Tier.override(arguments: [:], environment: ["CLIPBUBBLE_PRO": "1"], development: true) == true, "CLIPBUBBLE_PRO=1 in development")
    check(Tier.override(arguments: [:], environment: ["CLIPBUBBLE_PRO": "maybe"], development: true) == nil, "nonsense is ignored")
    check(Tier.override(arguments: [:], environment: [:], development: true) == nil, "nothing forced by default")
}

private func grandfatherTests() {
    let early = Grandfather.early, fresh = Grandfather.fresh
    var asked = 0
    let old: () -> Bool = { asked += 1; return true }
    check(Grandfather.decide(vault: nil, marker: nil, existingInstall: old) == early && asked == 1, "an existing install becomes an early supporter")
    check(Grandfather.decide(vault: nil, marker: nil, existingInstall: { false }) == fresh, "a fresh install is new")
    check(Grandfather.decide(vault: fresh, marker: nil, existingInstall: old) == fresh && asked == 1, "decided once: clips made since don't count")
    check(Grandfather.decide(vault: nil, marker: fresh, existingInstall: old) == fresh, "a cleared Keychain keeps the settings' decision")
    check(Grandfather.decide(vault: early, marker: fresh, existingInstall: old) == fresh, "new wins when they disagree")
    check(Grandfather.decide(vault: early, marker: nil, existingInstall: { false }) == early, "early stays early after the history is cleared")

    check(!Grandfather.existingInstall(clips: 0, settings: []), "nothing there is a fresh install")
    check(!Grandfather.existingInstall(clips: 0, settings: ["NSWindow Frame Something", Grandfather.markerKey, "AppleLanguages"]),
          "settings the system or this version writes don't count")
    check(Grandfather.existingInstall(clips: 3, settings: []), "clips in the store count")
    check(Grandfather.existingInstall(clips: 0, settings: ["onboarding.completed"]), "a finished setup counts")
    check(Grandfather.existingInstall(clips: 0, settings: ["sync.hosts"]), "linked devices count")

    let missing = testHome.appendingPathComponent("no-such-store.sqlite").path
    check(Grandfather.storedClips(at: missing) == 0 && !FileManager.default.fileExists(atPath: missing), "no store, no clips, and none made")
    DB().upsert(kind: "text", text: "from before Pro", file: nil, source: "ProTest", hash: "t:pro-grandfather")
    check(Grandfather.storedClips() > 0, "the store's clips are counted")

    // The launch path, with settings in this process's test domain and the record in memory.
    let defaults = Platform.defaults
    defaults.removeObject(forKey: Grandfather.markerKey)
    let vault = MemoryVault()
    let freshStore = ProStore(vault: vault, http: MockLicenseHTTP())
    freshStore.bootstrap(defaults: defaults, existingInstall: { false })
    check(vault.record?.install == fresh && defaults.string(forKey: Grandfather.markerKey) == fresh && !freshStore.isPro,
          "a fresh install records new in both places and starts free")
    let relaunch = ProStore(vault: vault, http: MockLicenseHTTP())
    relaunch.bootstrap(defaults: defaults, existingInstall: { true })
    check(!relaunch.isPro && relaunch.status == .free, "using the app afterwards doesn't make it an early supporter")
    defaults.removeObject(forKey: Grandfather.markerKey)
    let wiped = ProStore(vault: vault, http: MockLicenseHTTP())
    wiped.bootstrap(defaults: defaults, existingInstall: { true })
    check(!wiped.isPro && defaults.string(forKey: Grandfather.markerKey) == fresh, "deleting the settings doesn't either, and the marker comes back")

    defaults.removeObject(forKey: Grandfather.markerKey)
    let upgraderVault = MemoryVault()
    let upgrader = ProStore(vault: upgraderVault, http: MockLicenseHTTP())
    upgrader.bootstrap(defaults: defaults, existingInstall: { true })
    check(upgrader.isPro && upgrader.status == .earlySupporter && upgrader.statusText == "Pro (early supporter)" && Tier.isPro,
          "someone upgrading keeps Pro as an early supporter")
    check(upgraderVault.record?.install == early && defaults.string(forKey: Grandfather.markerKey) == early, "and it's recorded")
    defaults.removeObject(forKey: Grandfather.markerKey)
    Tier.set(false)
}

private func licenseAPITests() {
    let http = MockLicenseHTTP()
    let base = URL(string: "https://dodo.test")!
    func activate(_ key: String = "KEY-1") -> LicenseAnswer? {
        proWait { await LicenseAPI.activate(key: key, name: "Rohit's Mac", base: base, http: http) }
    }
    func validate() -> LicenseAnswer? { proWait { await LicenseAPI.validate(key: "KEY-1", instance: "lki_1", base: base, http: http) } }
    func deactivate() -> LicenseAnswer? { proWait { await LicenseAPI.deactivate(key: "KEY-1", instance: "lki_1", base: base, http: http) } }

    http.answer("activate", 201, #"{"id": "lki_1", "license_key_id": "lic_1", "name": "Rohit's Mac"}"#)
    check(activate() == .activated(instance: "lki_1"), "activate returns the instance id")
    check(http.last?.path == "/licenses/activate" && http.last?.body == ["license_key": "KEY-1", "name": "Rohit's Mac"],
          "activate sends the key and the computer's name")
    http.answer("activate", 200, #"{"id": "lki_2"}"#)
    check(activate() == .activated(instance: "lki_2"), "a 200 works too")
    http.answer("activate", 201, #"{"name": "no id"}"#)
    check(activate() == .offline, "an answer without an id isn't an activation")
    for (status, words) in [(403, "isn't active"), (404, "wasn't found"), (422, "already on 3 computers")] {
        http.answer("activate", status)
        if case .refused(let why)? = activate() { check(why.contains(words), "\(status) says \(words): \(why)") }
        else { check(false, "\(status) refuses the key") }
    }
    http.answer("activate", 500)
    check(activate() == .offline, "a server error is offline")
    http.offline(true)
    check(activate() == .offline, "no network is offline")
    http.offline(false)

    http.answer("validate", 200, #"{"valid": true}"#)
    check(validate() == .valid, "valid")
    check(http.last?.path == "/licenses/validate" && http.last?.body == ["license_key": "KEY-1", "license_key_instance_id": "lki_1"],
          "validate sends the key and this computer's instance")
    http.answer("validate", 200, #"{"valid": false}"#)
    check(validate() == .invalid, "not valid")
    http.answer("validate", 404)
    check(validate() == .invalid, "an unknown key is invalid")
    http.answer("validate", 403)
    check(validate() == .invalid, "a disabled key is invalid")
    for status in [422, 429, 500, 502] {
        http.answer("validate", status)
        check(validate() == .offline, "\(status) changes nothing")
    }
    http.answer("validate", 200, "<html>")
    check(validate() == .offline, "garbage changes nothing")
    http.offline(true)
    check(validate() == .offline, "offline changes nothing")
    http.offline(false)

    http.answer("deactivate", 200, "")
    check(deactivate() == .deactivated, "deactivate")
    check(http.last?.path == "/licenses/deactivate", "deactivate's path")
    http.answer("deactivate", 404)
    check(deactivate() == .deactivated, "already gone counts as deactivated")
    http.answer("deactivate", 500)
    check(deactivate() == .offline, "a server error keeps the key")

    check(LicenseAPI.clean("  KEY-1\n") == "KEY-1" && LicenseAPI.clean("\"KEY-1\"") == "KEY-1", "pasted keys are trimmed")

    // The state machine on its own.
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var r = ProRecord().applying(.activated(instance: "lki_1"), key: "KEY-1", at: t0)
    check(r.licensed && r.key == "KEY-1" && r.instance == "lki_1" && r.checked == t0.timeIntervalSince1970, "activation saves the key")
    check(!r.due(at: t0.addingTimeInterval(3600)) && r.due(at: t0.addingTimeInterval(25 * 3600)), "checked again after a day")
    r = r.applying(.offline, at: t0.addingTimeInterval(25 * 3600))
    check(r.licensed, "offline keeps Pro")
    check(!r.due(at: t0.addingTimeInterval(25.5 * 3600)) && r.due(at: t0.addingTimeInterval(26.1 * 3600)), "and waits an hour to try again")
    check(r.applying(.refused("x"), at: t0) == r, "a refusal of a new key leaves the old one alone")
    r = r.applying(.invalid, at: t0.addingTimeInterval(27 * 3600))
    check(!r.licensed && r.key == "KEY-1", "only an explicit invalid answer turns Pro off, and the key stays to check again")
    r = r.applying(.valid, at: t0.addingTimeInterval(28 * 3600))
    check(r.licensed, "a valid answer turns it back on")
    r = r.applying(.deactivated, at: t0)
    check(!r.licensed && r.key == nil && r.instance == nil && !r.due(at: t0.addingTimeInterval(1e6)), "deactivating forgets the key")
    check(!ProRecord().due(at: t0), "nothing to check without a key")
}

private func licenseStoreTests() {
    let http = MockLicenseHTTP()
    let vault = MemoryVault(ProRecord(install: Grandfather.fresh))
    let store = ProStore(vault: vault, http: http)
    store.showUpgrade = { _ in }
    store.base = URL(string: "https://dodo.test")!
    store.computerName = { "Test Mac" }
    var changes = 0
    store.onChange.append { changes += 1 }
    store.bootstrap(defaults: Platform.defaults, existingInstall: { false })
    check(!store.isPro && store.status == .free && store.statusText == "Free", "starts free")

    http.answer("activate", 422)
    store.activate("KEY-9")
    check(proUntil { !store.busy } && !store.isPro && store.note?.contains("already on 3 computers") == true, "a full key says so")

    http.answer("activate", 201, #"{"id": "lki_9"}"#)
    store.activate(" KEY-9 ")
    check(proUntil { store.isPro } && store.status == .pro && Tier.isPro && changes == 1, "activating turns Pro on")
    check(http.last?.body["name"] == "Test Mac" && http.last?.body["license_key"] == "KEY-9", "named after the computer, key trimmed")
    check(vault.record?.key == "KEY-9" && vault.record?.instance == "lki_9", "the key and instance are saved")

    http.offline(true)
    store.validate(force: true)
    check(proUntil { store.record.attempted != store.record.checked } && store.isPro, "offline at launch keeps Pro")
    http.offline(false)
    http.answer("validate", 500)
    store.recheck()
    check(proUntil { !store.busy } && store.isPro && store.note?.contains("Couldn't reach") == true, "a server error keeps Pro")

    // Relaunch from what was saved: still Pro before any check.
    let relaunched = ProStore(vault: vault, http: http)
    relaunched.bootstrap(defaults: Platform.defaults, existingInstall: { false })
    check(relaunched.isPro, "Pro comes back from the saved record, offline or not")
    store.bootstrap(defaults: Platform.defaults, existingInstall: { false })

    http.answer("validate", 200, #"{"valid": false}"#)
    store.recheck()
    check(proUntil { !store.busy } && !store.isPro && !Tier.isPro && store.note?.contains("no longer active") == true,
          "a revoked key drops to free")
    http.answer("validate", 200, #"{"valid": true}"#)
    store.recheck()
    check(proUntil { store.isPro }, "and a valid one restores it")

    http.answer("deactivate", 500)
    store.deactivate()
    check(proUntil { !store.busy } && store.isPro && store.record.key == "KEY-9", "deactivating offline keeps the key here")
    http.answer("deactivate", 200)
    store.deactivate()
    check(proUntil { !store.isPro } && store.record.key == nil && vault.record?.key == nil, "deactivating frees this computer")
    check(http.last?.body == ["license_key": "KEY-9", "license_key_instance_id": "lki_9"], "with this computer's instance")

    // clipbubble://activate?license_key=…
    http.answer("activate", 201, #"{"id": "lki_10"}"#)
    check(!store.handle(URL(string: "clipbubble://pair?h=x")!), "pairing links aren't ours")
    check(store.handle(URL(string: "clipbubble://activate?license_key=KEY-10%2CKEY-11&payment_id=pay_1")!), "an activate link is handled")
    check(proUntil { store.isPro } && store.record.key == "KEY-10", "and activates its first key")
    check(store.handle(URL(string: "clipbubble://activate?license_key=OTHER")!) && store.pendingKey == "OTHER" && store.record.key == "KEY-10",
          "a second link only fills in the field")

    // Early supporters keep Pro without a key, and a forced tier wins over everything.
    Platform.defaults.removeObject(forKey: Grandfather.markerKey)
    let early = ProStore(vault: MemoryVault(ProRecord(install: Grandfather.early)), http: http)
    early.bootstrap(defaults: Platform.defaults, existingInstall: { false })
    check(early.isPro && early.status == .earlySupporter, "early supporter")
    let forcedFree = ProStore(vault: MemoryVault(ProRecord(install: Grandfather.early)), http: http, forced: false)
    forcedFree.bootstrap(defaults: Platform.defaults, existingInstall: { false })
    check(!forcedFree.isPro, "-pro NO shows free even to an early supporter")
    let forcedPro = ProStore(vault: MemoryVault(ProRecord(install: Grandfather.fresh)), http: http, forced: true)
    forcedPro.bootstrap(defaults: Platform.defaults, existingInstall: { false })
    check(forcedPro.isPro && forcedPro.status == .pro, "-pro YES")
    Platform.defaults.removeObject(forKey: Grandfather.markerKey)
    Tier.set(false)
}

private func deviceLimitTests() {
    let phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPqR3mUOcskK0AMMwJekuAgZW350J/juYdkvePQaexfg"
    let linked = LinkedDevices.collect(direct: ["AAAA-1"], peers: ["clipbubble-air"], hosts: ["clipbubble-air", "direct:aaaa-1", "rog"],
                                       keys: [phone])
    check(linked == ["direct:aaaa-1", "ssh:clipbubble-air", "ssh:rog", "key:AAAAC3NzaC1lZDI1NTE5AAAAIPqR3mUOcskK0AMMwJekuAgZW350J/juYdkvePQaexfg"],
          "each device counts once, however it's linked: \(linked)")
    check(LinkedDevices.key(phone) == LinkedDevices.key(String(phone.split(separator: " ")[1])), "a key line and its base64 are the same device")

    check(Tier.canLink("direct:a", linked: [], pro: false), "free links the first device")
    check(!Tier.canLink("direct:b", linked: ["direct:a"], pro: false), "but not a second")
    check(Tier.canLink("direct:a", linked: ["direct:a"], pro: false), "linking the same one again is fine")
    check(Tier.canLink("direct:c", linked: ["direct:a", "ssh:b"], pro: true), "Pro links any number")
    check(!Tier.canLink("key:x", linked: ["ssh:rog"], pro: false), "SSH and Direct count the same")

    // The Direct Sync server turns away a new device when the hook says no, and saves nothing.
    let wasMayLink = DirectPeers.mayLink, wasRefused = DirectPeers.refusedForLimit
    defer { DirectPeers.mayLink = wasMayLink; DirectPeers.refusedForLimit = wasRefused }
    do {
        let engine = SyncEngine.shared
        let serverId = UUID().uuidString.lowercased(), clientId = UUID().uuidString.lowercased()
        let serverIdentity = try DirectIdentity.ephemeral(deviceId: serverId)
        let clientIdentity = try DirectIdentity.ephemeral(deviceId: clientId)
        let defaults = MemoryDefaults()
        let server = try DirectServer(engine: engine, identity: serverIdentity, name: "Free Mac", defaults: defaults, port: .any, advertise: false)
        defer { server.stop(); engine.queue.sync {} }
        guard proUntil({ server.port != nil }) else { return check(false, "the Direct listener becomes ready") }
        let refused = ProBox<String>()
        DirectPeers.mayLink = { _ in false }
        DirectPeers.refusedForLimit = { refused.set($0) }
        guard let qr = server.startQRPairing(addresses: ["127.0.0.1"]) else { return check(false, "a QR link") }
        let result = proWait { () -> String in
            do {
                _ = try await DirectPairingClient.pairQR(url: qr, localIdentity: clientIdentity, deviceId: clientId, name: "Second iPhone", os: "ios")
                return "linked"
            } catch { return error.localizedDescription }
        }
        check(result?.contains("free ClipBubble") == true, "the other device is told why: \(result ?? "nil")")
        check(refused.value == "Second iPhone" && DirectPeers.peer(id: clientId, defaults: defaults) == nil, "and nothing is saved")

        DirectPeers.mayLink = { _ in true }
        guard let again = server.startQRPairing(addresses: ["127.0.0.1"]) else { return check(false, "a second QR link") }
        let linkedNow = proWait { () -> String in
            do {
                _ = try await DirectPairingClient.pairQR(url: again, localIdentity: clientIdentity, deviceId: clientId, name: "Second iPhone", os: "ios")
                return "linked"
            } catch { return "\(error)" }
        }
        check(linkedNow == "linked" && DirectPeers.peer(id: clientId, defaults: defaults) != nil, "allowed, it links: \(linkedNow ?? "nil")")
        DirectPeers.mayLink = { _ in false }
        guard let relink = server.startQRPairing(addresses: ["127.0.0.1"]) else { return check(false, "a third QR link") }
        let relinked = proWait { () -> Bool in
            (try? await DirectPairingClient.pairQR(url: relink, localIdentity: clientIdentity, deviceId: clientId, name: "Second iPhone", os: "ios")) != nil
        }
        check(relinked == true, "a device that's already linked can link again at the limit")
    } catch {
        check(false, "Direct limit setup: \(error)")
    }
}

private func hiddenHistoryTests() {
    let db = DB()
    let now = Date()
    for (i, hours) in [1.0, 5, 23, 25, 30, 47, 100].enumerated() {
        db.insertIfMissing(kind: "text", text: "pro-window-\(i)", source: "ProWindow", hash: "t:pro-window-\(i)",
                           created: now.addingTimeInterval(-hours * 3600))
    }
    db.insertIfMissing(kind: "text", text: "pro-window-expired", source: "ProWindow", hash: "t:pro-window-expired",
                       created: now.addingTimeInterval(-8 * 86400))
    check(db.count(kind: nil, source: "ProWindow", query: nil, olderThanHours: 24) == 4, "four kept items are older than a day")
    check(db.count(kind: "image", source: "ProWindow", query: nil, olderThanHours: 24) == 0, "the count follows the filter")
    check(db.count(kind: nil, source: nil, query: "pro-window-4", olderThanHours: 24) == 1, "and the search")
    check(db.clips(source: "ProWindow", sinceHours: 24).count == 3, "free lists the last day")
    check(db.clips(source: "ProWindow").count == 7, "Pro lists the whole week, and nothing older")

    let model = Model()
    Tier.set(false)
    model.query = "pro-window"
    check(model.clips.count == 3 && model.locked == 4, "the panel shows a day and counts the rest: \(model.clips.count), \(model.locked)")
    let browser = HistoryBrowser(model: model)
    browser.query = "pro-window"
    check(browser.clips.count == 3 && browser.count == 3 && browser.locked == 4, "so does the History page")
    Tier.set(true)
    model.reload()
    browser.reload()
    check(model.clips.count == 7 && model.locked == 0 && browser.clips.count == 7 && browser.locked == 0, "Pro hides nothing")
    check(db.clips(limit: 1000).contains { $0.hash == "t:pro-window-6" }, "and free never deleted anything")
    Tier.set(false)
}
