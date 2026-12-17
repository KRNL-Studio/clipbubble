import AppKit
import UserNotifications

/// Something that keeps a linked device from syncing until a person fixes it. A computer that's only asleep or away
/// isn't one: those links come back by themselves.
struct LinkIssue: Equatable, Identifiable {
    enum Fix: Equatable { case devices, remoteLogin, retry(String) }
    let id: String
    let title: String
    let detail: String
    let fix: Fix
}

/// Watches every link for trouble ClipBubble can't fix itself, and says so: a banner in the panel and on the Devices
/// page, a mark on the bubble, and one notification per problem. Main thread only.
final class LinkHealth: ObservableObject {
    static let shared = LinkHealth()

    /// Everything the verdict depends on, so it can be tested without a network or an SSH server.
    struct Facts {
        struct Link { let alias: String, name: String, state: LinkState, since: Double }
        var now = 0.0
        var paused = false
        /// Names of the iPhones that link over SSH, and of those linked directly.
        var sshPhones: [String] = []
        var directPhones: [String] = []
        var remoteLogin = true
        /// The sshd file whose rules turn away everyone on this network, and when it last changed.
        var blockedBy: String?
        var ruleChanged = 0.0
        /// When an iPhone's key was last added, and when an iPhone last got through over SSH.
        var phonePaired = 0.0
        var phoneSeen = 0.0
        /// Why nothing here is listening for directly linked devices.
        var directDown: String?
        var links: [Link] = []
    }

    /// How long an iPhone gets to connect after its key is added.
    static let phoneGrace = 30.0
    /// An SSH server or ClipBubble restarting over there looks like this for a moment.
    static let linkGrace = 120.0

    static func issues(_ f: Facts) -> [LinkIssue] {
        guard !f.paused else { return [] }
        var out: [LinkIssue] = []
        // An iPhone that also links directly doesn't need SSH any more.
        let direct = Set(f.directPhones.map(AuthorizedKeys.label))
        let phones = f.sshPhones.filter { !direct.contains(AuthorizedKeys.label($0)) }
        if let phone = phones.first {
            let relink = "Link it with Show QR Code instead, which doesn't use SSH."
            if !f.remoteLogin {
                out.append(LinkIssue(id: "remote-login", title: "\(phone) can't connect",
                                     detail: "It links over SSH, and Remote Login is off on this Mac. Turn it on, or: \(relink)", fix: .remoteLogin))
            } else if let file = f.blockedBy, f.phoneSeen <= max(f.ruleChanged, f.phonePaired) {
                out.append(LinkIssue(id: "ssh-rule", title: "\(phone) is being turned away",
                                     detail: "This Mac's SSH settings (\(file)) don't accept devices on this network. \(relink)", fix: .devices))
            } else if f.phonePaired > f.phoneSeen, f.now - f.phonePaired > phoneGrace {
                out.append(LinkIssue(id: "phone-silent", title: "\(phone) was added but hasn't connected",
                                     detail: "Open ClipBubble on it, on the same Wi-Fi as this Mac. If that doesn't help: \(relink)", fix: .devices))
            }
        }
        if let why = f.directDown {
            out.append(LinkIssue(id: "direct-listener", title: "Linked devices can't reach this Mac",
                                 detail: "Direct Sync couldn't start. Quit ClipBubble and open it again. (\(why))", fix: .devices))
        }
        for l in f.links {
            guard let (detail, fix) = trouble(l.state, alias: l.alias, held: f.now - l.since) else { continue }
            out.append(LinkIssue(id: "link:\(l.alias):\(l.state.kind)", title: "\(l.name) isn't syncing", detail: detail, fix: fix))
        }
        return out
    }

    private static func trouble(_ s: LinkState, alias: String, held: Double) -> (String, LinkIssue.Fix)? {
        switch s {
        case .connecting, .live, .offline, .unresolved: return nil
        // A direct link has no SSH server to refuse it: the app there is closed, or the computer is off.
        case .refused where DirectPeers.isDirect(alias): return nil
        case .refused, .appNotRunning: return held > linkGrace ? (s.text + ".", .retry(alias)) : nil
        case .unknownHost, .hostKeyChanged, .needsKeyAuth, .notInstalled, .versionMismatch: return (s.text + ".", .devices)
        }
    }

    @Published private(set) var issues: [LinkIssue] = []
    /// Tells the person about new problems outside the app. Set once at launch; tests leave it empty.
    var notify: ([LinkIssue]) -> Void = { _ in }

    private static let notifiedKey = "health.notified"
    private var since: [String: (kind: String, at: Double)] = [:]
    private var ssh: (remoteLogin: Bool, rule: SSHAccess.Rule?) = (true, nil)
    private var timer: Timer?

    func start() {
        checkSSH()
        timer = .scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 15
    }

    /// Reads this Mac's SSH setup again: at launch, after linking, and when the Devices page opens.
    func checkSSH() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let phones = !AuthorizedKeys.phones().isEmpty
            let found = phones ? (PairingServer.remoteLoginOn(), SSHAccess.blocking()) : (true, nil)
            DispatchQueue.main.async { self?.ssh = found; self?.refresh() }
        }
    }

    func refresh() {
        let engine = SyncEngine.shared, defaults = Platform.defaults, now = Date().timeIntervalSince1970
        let hosts = SyncEngine.enabledHosts
        since = since.filter { hosts.contains($0.key) }
        var f = Facts()
        f.now = now
        f.paused = SyncEngine.paused
        f.sshPhones = AuthorizedKeys.phones().map(\.name)
        f.directPhones = DirectPeers.all.filter { $0.os == "ios" }.map(\.name)
        f.remoteLogin = ssh.remoteLogin
        f.blockedBy = ssh.rule?.file
        f.ruleChanged = ssh.rule?.changed ?? 0
        f.phonePaired = defaults.double(forKey: "sync.phonePaired")
        f.phoneSeen = defaults.double(forKey: "sync.phoneSeen")
        f.directDown = DirectPeers.all.isEmpty ? nil : DirectRuntime.shared.failure
        f.links = hosts.compactMap { alias in
            guard let state = engine.statuses[alias] else { return nil }
            // A retry passes through Connecting…, which says nothing about whether the trouble is over.
            if since[alias] == nil || (state != .connecting && since[alias]?.kind != state.kind) { since[alias] = (state.kind, now) }
            let name = Peers.peer(alias)?.name ?? DirectPeers.deviceId(from: alias).flatMap { DirectPeers.peer(id: $0)?.name } ?? alias
            return .init(alias: alias, name: name, state: state, since: since[alias]!.at)
        }
        update(Self.issues(f), connecting: Set(f.links.filter { $0.state == .connecting }.map(\.alias)))
    }

    func update(_ found: [LinkIssue], connecting: Set<String> = []) {
        // Keep a problem on screen while its link tries again, rather than blinking it away and back.
        let held = issues.filter { old in connecting.contains { old.id.hasPrefix("link:\($0):") } && !found.contains { $0.id == old.id } }
        let next = found + held
        if issues != next { issues = next }
        let told = Set(Platform.defaults.stringArray(forKey: Self.notifiedKey) ?? [])
        let ids = Set(next.map(\.id))
        let new = next.filter { !told.contains($0.id) }
        // A problem that went away may be told again if it comes back.
        if told != ids { Platform.defaults.set(ids.sorted(), forKey: Self.notifiedKey) }
        if !new.isEmpty { notify(new) }
    }

    func fix(_ issue: LinkIssue, open: (AppPage) -> Void) {
        switch issue.fix {
        case .devices: open(.devices)
        case .retry(let alias): SyncEngine.shared.redial(alias)
        case .remoteLogin: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!)
        }
    }
}

extension LinkIssue {
    var button: String {
        switch fix {
        case .devices: return "Fix…"
        case .remoteLogin: return "Open Sharing…"
        case .retry: return "Try Again"
        }
    }
}

/// One system notification per problem. Asks for permission only when there's first something to say.
final class LinkAlerts: NSObject, UNUserNotificationCenterDelegate {
    private let open: () -> Void

    init(open: @escaping () -> Void) {
        self.open = open
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func post(_ issues: [LinkIssue]) {
        let content = UNMutableNotificationContent()
        content.title = issues.count == 1 ? issues[0].title : "\(issues.count) devices aren't syncing"
        content.body = issues.count == 1 ? issues[0].detail : issues.map(\.title).joined(separator: "\n")
        let request = UNNotificationRequest(identifier: "link-health", content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { allowed, _ in if allowed { center.add(request) } }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async { self.open(); done() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner]) }
}

/// Whether this Mac's SSH server would turn away a device on the local network, judging by who its settings allow.
/// Checking port 22 from here can't tell: these rules usually let the Mac itself in.
enum SSHAccess {
    struct Rule: Equatable { let file: String, changed: Double }

    static func blocking() -> Rule? {
        let dir = "/etc/ssh/sshd_config.d"
        let more = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { "\(dir)/\($0)" }
        let files = (more + ["/etc/ssh/sshd_config"]).compactMap { path in
            (try? String(contentsOfFile: path, encoding: .utf8)).map { (path, $0) }
        }
        let lan = PairingServer.addresses().filter { isIPv4($0) && !inRange($0, "100.64.0.0/10") }
        // One address that gets in is enough for the iPhone.
        let blocked = lan.compactMap { blocking(user: NSUserName(), address: $0, files: files) }
        guard let file = blocked.first, blocked.count == lan.count else { return nil }
        let changed = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        return Rule(file: file, changed: changed?.timeIntervalSince1970 ?? 0)
    }

    /// The file that keeps `user` at `address` out, or nil when they get in or the rules are more than this reads.
    static func blocking(user: String, address: String, files: [(path: String, text: String)]) -> String? {
        var allowFile: String?
        var allowed = false
        for (path, text) in files {
            for line in text.split(whereSeparator: \.isNewline) {
                let words = line.prefix { $0 != "#" }.split { $0 == " " || $0 == "\t" || $0 == "=" }.map(String.init)
                guard let key = words.first?.lowercased() else { continue }
                // What follows applies only to some connections.
                if key == "match" { break }
                guard key == "allowusers" || key == "denyusers" else { continue }
                let patterns = words.dropFirst().map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                if patterns.contains(where: { $0.hasPrefix("!") }) { return nil }
                let hit = patterns.contains { matches($0, user: user, address: address) }
                if key == "denyusers" { if hit { return path } } else {
                    if allowFile == nil { allowFile = path }
                    allowed = allowed || hit
                }
            }
        }
        return allowed ? nil : allowFile
    }

    private static func matches(_ pattern: String, user: String, address: String) -> Bool {
        guard let at = pattern.lastIndex(of: "@") else { return fnmatch(pattern, user, 0) == 0 }
        let host = String(pattern[pattern.index(after: at)...])
        return fnmatch(String(pattern[..<at]), user, 0) == 0 && (host.contains("/") ? inRange(address, host) : fnmatch(host, address, 0) == 0)
    }

    static func isIPv4(_ s: String) -> Bool { number(s) != nil }

    private static func number(_ s: String) -> UInt32? {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
    }

    static func inRange(_ address: String, _ cidr: String) -> Bool {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let a = number(address), let base = number(String(parts[0])), let bits = Int(parts[1]), (0...32).contains(bits) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - UInt32(bits))
        return a & mask == base & mask
    }
}
