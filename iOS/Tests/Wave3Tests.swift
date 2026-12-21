import Foundation
import SQLite3

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
        exit(1)
    }
}

func eventually(_ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(5)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    } while Date() < end
    return false
}

@main
struct Wave3Tests {
    static func main() async throws {
        if CommandLine.arguments.count > 1 {
            let file = URL(fileURLWithPath: CommandLine.arguments[1])
            guard let hash = ShareOutbox.saveFile(file, name: "shared-original.bin") else { exit(1) }
            print(hash)
            return
        }
        try transportTests()
        try pairingTests()
        try await outboxTests()
        companionHistoryTests()
        print("All Wave 3 Swift host tests passed")
    }

    private static func companionHistoryTests() {
        let db = DB()
        let query = "companion-week-" + UUID().uuidString
        for day in [0, 2, 6, 8] {
            let value = query + String(day)
            db.insertIfMissing(kind: "text", text: value, source: "Notes", hash: "t:" + sha(value),
                               created: Date().addingTimeInterval(-Double(day) * 86_400))
        }
        for limit in [60, 300, 5000] {
            let history = db.clips(limit: limit, query: query, preview: true)
            require(history.map(\.text) == [0, 2, 6].map { query + String($0) }, "every companion surface reads the retained week")
        }
        print("PASS free companion history across Recent, Library and keyboard")
    }

    private static func pairingTests() throws {
        let id = UUID().uuidString.lowercased()
        let fingerprint = String(repeating: "a", count: 64)
        let code = String(repeating: "b", count: 32)
        let direct = try requireURL("clipbubble://direct?v=2&id=\(id)&fp=\(fingerprint)&h=macbook.local&p=47822&c=\(code)&n=MacBook%20Pro&os=macos")
        let legacy = try requireURL("clipbubble://pair?h=macbook.local&p=47823&c=123456")
        let other = try requireURL("https://direct?h=macbook.local")
        require(Pairing.QRRoute(direct) == .direct && Pairing.Link(direct) == nil, "Direct QR bypasses legacy pairing")
        require(Pairing.QRRoute(legacy) == .ssh && Pairing.Link(legacy)?.hosts == ["macbook.local"], "legacy QR still parses")
        require(Pairing.QRRoute(other) == nil, "non-ClipBubble URL cannot start pairing")

        let peer = DirectPeer(id: id, name: "MacBook Pro", os: "macos", fingerprint: fingerprint,
                              addresses: ["macbook.local"], port: 47822, lastSeen: 0)
        DirectPeers.save(peer)
        let alias = DirectPeers.alias(for: id)
        let sshAlias = "you@macbook.local"
        require(Pairing.displayName(for: alias) == peer.name, "offline Direct aliases show the saved name")
        require(Pairing.displayName(for: alias, reportedName: "New name") == peer.name, "Direct names come from the saved peer")
        require(Pairing.displayName(for: sshAlias) == "macbook.local", "SSH aliases retain their display fallback")
        require(LinkState.refused.phoneText(for: alias).contains("ClipBubble is open"), "Direct refusal points to ClipBubble")
        require(LinkState.refused.phoneText(for: sshAlias).contains("Remote Login or SSH"), "SSH refusal keeps SSH guidance")
        require(LinkState.offline(.now).phoneText(for: alias).contains("same Wi-Fi"), "an offline Direct link says what it needs")
        require(!LinkState.offline(.now).phoneText(for: sshAlias).contains("Wi-Fi"), "an SSH link can work from another network")

        linkTrouble(direct: alias, ssh: sshAlias, id: id)

        Platform.defaults.set([alias, sshAlias], forKey: "sync.hosts")
        Pairing.unlinkDirect(id: id)
        require(DirectPeers.peer(id: id) == nil, "unlink removes the trusted Direct peer")
        require(SyncEngine.enabledHosts == [sshAlias], "unlink disables the Direct host and preserves SSH hosts")
        Platform.defaults.removeObject(forKey: "sync.hosts")
        print("PASS Direct and SSH QR routing, link names, failure copy, and Direct unlink cleanup")
    }

    private static func requireURL(_ string: String) throws -> URL {
        guard let url = URL(string: string) else { throw URLError(.badURL) }
        return url
    }

    @MainActor
    private static func outboxTests() async throws {
        let fm = FileManager.default
        let origin = Paths.dir.appendingPathComponent("provider.bin")
        require(fm.createFile(atPath: origin.path, contents: nil), "create a provider file")
        let file = try FileHandle(forWritingTo: origin)
        let size = UInt64(Sync.autoFetchLimit) + 1024
        try file.truncate(atOffset: size)
        try file.close()

        ShareOutbox.forwardWakeups()
        var notified = false
        let observer = NotificationCenter.default.addObserver(forName: ShareOutbox.saved, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { notified = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let hash = try saveFromOtherProcess(origin.path)
        let db = DB()
        guard let clip = db.clip(hash: hash), let path = clip.paths.first else {
            require(false, "main process reads committed share from SQLite")
            return
        }
        require(clip.source == ShareOutbox.source && !clip.remote && clip.origin.isEmpty, "share is a local outbox item")
        let stagedSize = try fm.attributesOfItem(atPath: path)[.size] as? NSNumber
        require(stagedSize?.uint64Value == size, "the committed row references a complete file")
        try fm.removeItem(at: origin)
        let wakeDeadline = ContinuousClock.now + .seconds(3)
        while !notified, ContinuousClock.now < wakeDeadline { try await Task.sleep(for: .milliseconds(20)) }
        require(notified, "share process wakes the main process via Darwin notification")

        Platform.defaults.set(["loopback-test"], forKey: "sync.hosts")
        let timedOut = await Courier.deliverSaved([hash], timeout: 0.1)
        require(timedOut.contains("will sync when connected"), "timeout reports the item was saved")
        let cancelled = Task { await Courier.deliverSaved([hash]) }
        try await Task.sleep(for: .milliseconds(150))
        cancelled.cancel()
        let early = await cancelled.value
        require(early == timedOut, "early cancellation reports durable save")
        Platform.defaults.removeObject(forKey: "sync.hosts")
        require(DB().clip(hash: hash)?.paths == [path] && fm.fileExists(atPath: path), "timeout and cancellation preserve the row and bytes")
        print("PASS cross-process Share commit and wakeup, timeout and early cancellation")

        let sent = Paths.dir.appendingPathComponent("sent")
        var sqlite: OpaquePointer?
        require(sqlite3_open(Paths.db.path, &sqlite) == SQLITE_OK, "open real SQLite database")
        defer { sqlite3_close_v2(sqlite) }
        let reject = """
            CREATE TRIGGER reject_share BEFORE INSERT ON clips WHEN NEW.source = 'Share'
            BEGIN SELECT RAISE(ABORT, 'test DB failure'); END;
            """
        require(sqlite3_exec(sqlite, reject, nil, nil, nil) == SQLITE_OK, "inject a SQLite failure")
        require(ShareOutbox.saveFile(URL(fileURLWithPath: path), name: "rejected.bin") == nil, "surface DB write failure")
        require(sqlite3_exec(sqlite, "DROP TRIGGER reject_share", nil, nil, nil) == SQLITE_OK, "restore writes")
        let abandoned = sent.appendingPathComponent("share-" + UUID().uuidString)
        let scratch = sent.appendingPathComponent(".share-" + UUID().uuidString)
        for orphan in [abandoned, scratch] { try fm.createDirectory(at: orphan, withIntermediateDirectories: false) }
        ShareOutbox.recover()
        let folders = try fm.contentsOfDirectory(atPath: sent.path)
        require(folders == [URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent],
                "failed stage and interrupted stages leave only the committed file")
        print("PASS SQLite failure rollback and orphan recovery")

        try syncOutbox(hash, path: path, tick: clip.created.timeIntervalSince1970)
        db.delete(hash: hash)
        require(db.stamp(hash: hash)?.deleted == true && !fm.fileExists(atPath: path), "tombstone removes the staged file")
        print("PASS automatic large-file offer, idempotent reconciliation, tombstone cleanup")
    }

    private static func saveFromOtherProcess(_ path: String) throws -> String {
        let extensionProcess = Process()
        extensionProcess.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        extensionProcess.arguments = [path]
        let result = Pipe()
        extensionProcess.standardOutput = result
        try extensionProcess.run()
        extensionProcess.waitUntilExit()
        require(extensionProcess.terminationStatus == 0, "separate share process commits before exiting")
        return String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func syncOutbox(_ hash: String, path: String, tick: Double) throws {
        let engine = SyncEngine.shared
        let stamp = Stamp(hash: hash, time: tick, deleted: false)
        for peerHasItem in [false, true] {
            let ssh = try Loopback()
            defer { ssh.shutdown() }
            let s = Session(transport: ssh.transport, engine: engine)
            let closed = DispatchSemaphore(value: 0)
            engine.queue.sync {
                ShareSync.observe(s, over: ssh.transport)
                s.onClose = { closed.signal() }
                engine.begin(s)
            }
            try ssh.beginServerReads()
            let hello = Hello(proto: Sync.proto, device: "share-peer", name: "Receiver", os: "macos", version: "test",
                              clock: Date().timeIntervalSince1970)
            try ssh.send(Frame.hello(hello).encoded() + Frame.summary(peerHasItem ? [stamp] : []).encoded()).wait()
            require(eventually { engine.queue.sync { s.summarized } }, "peer is reconciled")
            if !peerHasItem {
                require(eventually { ssh.frames().contains(.offer(hash: hash)) }, "offline outbox automatically offers a large shared file")
            }
            ShareSync.refresh()
            ShareSync.refresh()
            engine.queue.sync {}
            engine.queue.sync { s.send(.ping(42)) }
            require(eventually { ssh.frames().contains(.ping(42)) }, "replay flushes")
            let frames = ssh.frames()
            require(frames.filter { $0 == .offer(hash: hash) }.count == (peerHasItem ? 0 : 1), "only one offer for a peer missing the item")
            let puts = frames.filter { if case .put(let entry) = $0 { return entry.hash == hash }; return false }
            require(puts.count == (peerHasItem ? 0 : 1), "same hash converges without duplicate puts")
            if peerHasItem {
                let live = try saveFromOtherProcess(path)
                ShareSync.refresh()
                require(eventually { ssh.frames().contains(.offer(hash: live)) }, "wake picks up a new share on an existing link")
                let db = DB()
                db.delete(hash: live)
                require(eventually {
                    ssh.frames().contains { if case .tombstone(let stamp) = $0 { return stamp.hash == live }; return false }
                }, "deletion propagates on the existing link")
            }
            ssh.disconnect()
            require(closed.wait(timeout: .now() + 5) == .success, "session closes before reconnect")
        }
    }

    /// What the iPhone warns about, and which old link a direct one takes the place of.
    static func linkTrouble(direct: String, ssh: String, id: String) {
        let now = 1_000_000.0
        func find(_ state: LinkState, _ alias: String, lastLive: Double = 0) -> LinkTrouble? {
            LinkTrouble.find(alias: alias, name: "MacBook", state: state, lastLive: lastLive, now: now)
        }
        func hello(_ device: String) -> LinkState {
            .live(Hello(proto: Sync.proto, device: device, name: "MacBook", os: "macos", version: "test", clock: 0))
        }
        require(find(hello(id), ssh) == nil && find(.connecting, ssh) == nil, "a working or connecting link has no warning")
        let refused = find(.needsKeyAuth(""), ssh, lastLive: now - 60)
        require(refused?.relink == true && refused?.detail.contains("SSH settings") == true, "a refused login says why and offers to link again")
        require(find(.offline(Date()), ssh, lastLive: now - 3600) == nil, "a computer asleep for an hour isn't a warning")
        require(find(.offline(Date()), ssh, lastLive: now - 2 * 86400)?.detail.contains("Last synced") == true, "one gone for days is")
        require(find(.refused, direct)?.detail.contains("hasn't synced yet") == true, "one that never synced is")

        let hosts = [direct, ssh]
        func old(_ addresses: [String], _ name: String = "Other", _ statuses: [String: LinkState] = [:]) -> [String] {
            Pairing.sshLinks(to: id, addresses: addresses, name: name, in: hosts, statuses: statuses)
        }
        Addresses.save(["macbook.local", "192.168.1.84"], for: ssh)
        defer { Addresses.forget(ssh) }
        require(old(["MacBook.local"]) == [ssh], "the same .local name is the same computer")
        require(old(["192.168.1.84"]).isEmpty, "an address alone isn't, since it can move")
        require(old(["192.168.1.84"], "MacBook") == [ssh], "an address and the name are")
        require(old([], "MacBook").isEmpty, "a name alone isn't")
        require(old([], "x", [ssh: hello(id)]) == [ssh], "a live link knows its computer")
        require(old(["macbook.local"], "x", [ssh: hello("another")]).isEmpty, "and that it's a different one")
    }
}
