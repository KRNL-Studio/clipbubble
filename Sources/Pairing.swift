import AppKit
import CoreImage
import Network
import SystemConfiguration

/// Links an iPhone or another computer without Terminal. The QR code carries this Mac's addresses and a one-time code; a
/// computer types the address and a short code instead. The other side sends its SSH key back over the local network,
/// and the key goes into ~/.ssh/authorized_keys allowed to run only ClipBubble's relay.
final class PairingServer {
    private var expires = Date.distantPast
    private let code = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    /// The code a person types on another computer. Short, so a few wrong guesses end the listener.
    let shortCode = LinkCode.make()
    private var wrong = 0
    static let maxWrong = 5
    private let queue = DispatchQueue(label: "clipbubble.pairing")
    private var listener: NWListener?
    /// Main thread: the link to put in the QR code, once the listener has a port.
    var onReady: (URL) -> Void = { _ in }
    /// Main thread: a phone or computer was added, with its name.
    var onPaired: (String) -> Void = { _ in }
    /// Main thread: too many wrong codes, so it stopped listening.
    var onGaveUp: () -> Void = {}
    private(set) var port: UInt16 = 0

    /// Asked before a phone or computer this Mac hasn't linked is added, with its key. ClipBubble Pro sets it.
    static var mayLink: (_ key: String) -> Bool = { _ in true }
    static var limitMessage: () -> String = { "" }
    /// Main thread: a device was turned away by `mayLink`.
    var onLimit: () -> Void = {}

    /// The port Linux and Windows use too, so one firewall rule covers every computer. Any free port does if it's taken.
    static let fixedPort: UInt16 = 47821

    func start() { listen(on: NWEndpoint.Port(rawValue: Self.fixedPort)!) }

    private func listen(on port: NWEndpoint.Port) {
        guard let l = try? NWListener(using: .tcp, on: port) else { return port == .any ? () : listen(on: .any) }
        listener = l
        expires = Date().addingTimeInterval(600)
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.stateUpdateHandler = { [weak self] state in
            // A taken port only shows up here, after the listener was made: try again on any free one.
            if case .failed = state, port != .any, let self, self.listener === l {
                l.cancel()
                return self.listen(on: .any)
            }
            guard case .ready = state, let self, let port = l.port?.rawValue else { return }
            self.port = port
            let url = self.link(port: port)
            DispatchQueue.main.async { self.onReady(url) }
        }
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func link(port: UInt16) -> URL {
        var c = URLComponents()
        c.scheme = "clipbubble"
        c.host = "pair"
        c.queryItems = [.init(name: "u", value: NSUserName()), .init(name: "h", value: Self.addresses().joined(separator: ",")),
                        .init(name: "p", value: String(port)), .init(name: "c", value: code),
                        .init(name: "n", value: SyncEngine.shared.name)]
        return c.url!
    }

    /// What to type on another computer's Add a computer: this Mac's .local name (with the port if it isn't the usual one).
    var typedAddress: String {
        let a = Self.addresses().first ?? "this Mac"
        return port == 0 || port == Self.fixedPort ? a : "\(a):\(port)"
    }

    /// The .local name first, since it survives a new IP address; then every non-loopback IPv4 address.
    static func addresses() -> [String] {
        var out: [String] = []
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { out.append(name + ".local") }
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0 else { return out }
        defer { freeifaddrs(ifs) }
        var p = ifs
        while let i = p?.pointee {
            defer { p = i.ifa_next }
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), i.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  i.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254."), !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    /// One request line of JSON in, one line out.
    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        var buf = Data()
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] d, _, done, err in
                guard let self else { return c.cancel() }
                if let d { buf.append(d) }
                if let nl = buf.firstIndex(of: 10) { return self.answer(Data(buf[..<nl]), on: c) }
                if done || err != nil || buf.count > 8192 { return c.cancel() }
                read()
            }
        }
        read()
    }

    private func answer(_ line: Data, on c: NWConnection) {
        var reply: [String: Any] = ["ok": false]
        let req = try? JSONSerialization.jsonObject(with: line) as? [String: String]
        let given = req?["code"] ?? ""
        if given == code || LinkCode.same(given, shortCode), Date() < expires, let key = req?["key"], let name = req?["name"] {
            guard Self.mayLink(key) else {
                reply["error"] = Self.limitMessage()
                SyncLog.write("pairing with \(name) refused: free links one device")
                DispatchQueue.main.async { self.onLimit() }
                return send(reply, on: c)
            }
            do {
                try AuthorizedKeys.add(key: key, name: name)
                reply = ["ok": true, "user": NSUserName(), "name": SyncEngine.shared.name, "hostKey": Self.hostKey() ?? ""]
                SyncLog.write("paired with \(name)")
                Platform.defaults.set(Date().timeIntervalSince1970, forKey: "sync.phonePaired")
                stop()
                DispatchQueue.main.async { self.onPaired(name) }
            } catch {
                reply["error"] = "\(error)"
            }
        } else {
            wrong += 1
            reply["error"] = "That code isn't right. Check it on this computer and try again."
            if wrong >= Self.maxWrong {
                reply["error"] = "Too many wrong codes, so this computer stopped linking. Open Link iPhone… there again for a new code."
                SyncLog.write("pairing stopped after \(wrong) wrong codes")
                stop()
                DispatchQueue.main.async { self.onGaveUp() }
            }
        }
        send(reply, on: c)
    }

    private func send(_ reply: [String: Any], on c: NWConnection) {
        var out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
        out.append(10)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    /// The key sshd shows clients, so the phone can check it's talking to this Mac from the first connection.
    static func hostKey() -> String? {
        guard let s = try? String(contentsOfFile: "/etc/ssh/ssh_host_ed25519_key.pub", encoding: .utf8) else { return nil }
        return s.split(separator: " ").prefix(2).joined(separator: " ")
    }

    static func qr(_ url: URL) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: img)
        let ns = NSImage(size: rep.size)
        ns.addRepresentation(rep)
        return ns
    }

    /// Remote Login is what the phone's SSH connection reaches.
    static func remoteLoginOn() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(22).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
}

/// ~/.ssh/authorized_keys, which holds keys that aren't ClipBubble's. Every line it doesn't own stays byte for byte:
/// one invalid byte or a CRLF must never make the file read as empty, or the rewrite would drop the owner's keys.
enum AuthorizedKeys {
    enum Failure: Error { case badKey }

    static var file: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/authorized_keys") }

    /// Adds the phone's key, limited to running this app's relay: no shell, no forwarding, no terminal.
    static func add(key: String, name: String, to file: URL = AuthorizedKeys.file) throws {
        let parts = key.split(separator: " ")
        guard parts.count == 2, parts[0] == "ssh-ed25519", parts[1].allSatisfy({ $0.isLetter || $0.isNumber || "+/=".contains($0) }),
              let exe = Bundle.main.executablePath, !exe.contains("'") else { throw Failure.badKey }
        let label = label(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Pairing the same phone again replaces its line, so a moved app gets a working path.
        var kept = try lines(of: file).filter { $0.range(of: Data(parts[1].utf8)) == nil }
        while kept.last?.isEmpty == true { kept.removeLast() }
        kept.append(Data("restrict,command=\"'\(exe)' --peer\" \(key) ClipBubble on \(label)".utf8))
        try write(kept, to: file)
    }

    /// The name as it's kept in the file.
    static func label(_ name: String) -> String {
        String(name.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }.prefix(40))
    }

    /// The phones linked to this computer, by the name each one gave and the key that identifies it.
    static func phones(in file: URL = AuthorizedKeys.file) -> [(name: String, key: String)] {
        ((try? lines(of: file)) ?? []).compactMap { line in
            let text = String(decoding: line, as: UTF8.self)
            guard text.hasPrefix("restrict,command="), let r = text.range(of: " ClipBubble on ") else { return nil }
            let fields = text[..<r.lowerBound].split(separator: " ")
            guard fields.count >= 2, fields[fields.count - 2] == "ssh-ed25519" else { return nil }
            return (String(text[r.upperBound...]), String(fields[fields.count - 1]))
        }
    }

    /// Takes a phone's line out, leaving every other line as it was.
    static func remove(key: String, from file: URL = AuthorizedKeys.file) throws {
        try write(try lines(of: file).filter { $0.range(of: Data(key.utf8)) == nil }, to: file)
    }

    private static func lines(of file: URL) throws -> [Data] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try Data(contentsOf: file).split(separator: 10, omittingEmptySubsequences: false).map { Data($0) }
    }

    private static func write(_ lines: [Data], to file: URL) throws {
        // Written through a symlink, so a key file kept in dotfiles stays linked.
        let target = file.resolvingSymlinksInPath()
        var lines = lines
        while lines.last?.isEmpty == true { lines.removeLast() }
        try Data(lines.joined(separator: [10]) + [10]).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
}
