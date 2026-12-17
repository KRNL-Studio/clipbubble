import Foundation

/// What ClipBubble warns about, and what it leaves alone.
func linkHealthTests() {
    // The rule that broke an iPhone's link: key-only SSH for Tailscale and this Mac itself.
    let rule = """
    # reachable only over Tailscale
    PasswordAuthentication no
    AllowUsers sam@100.64.0.0/10 sam@fd7a:115c:a1e0::/48 sam@127.0.0.1 sam@::1
    """
    func blocked(_ address: String, _ text: String, user: String = "sam") -> Bool {
        SSHAccess.blocking(user: user, address: address, files: [("rules", text), ("main", "UsePAM yes")]) == "rules"
    }
    check(blocked("192.168.1.84", rule), "an AllowUsers list without this network keeps the iPhone out")
    check(!blocked("100.104.83.65", rule), "an address inside an allowed range gets in")
    check(!blocked("127.0.0.1", rule), "this Mac gets in, which is why testing port 22 from here proves nothing")
    check(!blocked("192.168.1.84", rule + "\nAllowUsers sam@192.168.1.0/24"), "lists add up")
    check(!blocked("192.168.1.84", "allowusers sam"), "a user without a host is let in from anywhere")
    check(blocked("192.168.1.84", "AllowUsers alex"), "a list without this user keeps them out")
    check(!blocked("192.168.1.84", "AllowUsers s*@192.168.1.*"), "wildcards match")
    check(blocked("192.168.1.84", "DenyUsers sam@192.168.0.0/16"), "DenyUsers counts too")
    check(!blocked("192.168.1.84", "# AllowUsers alex"), "comments don't count")
    check(!blocked("192.168.1.84", "Match Address 10.0.0.0/8\nAllowUsers alex"), "a Match block is for other connections")
    check(!blocked("192.168.1.84", "AllowUsers !alex sam"), "rules it can't read aren't guessed at")
    check(!blocked("192.168.1.84", ""), "no rules, no warning")
    check(SSHAccess.inRange("10.1.2.3", "0.0.0.0/0") && !SSHAccess.inRange("10.1.2.3", "10.1.2.4/32"), "the ends of the mask work")

    typealias Facts = LinkHealth.Facts
    func ids(_ change: (inout Facts) -> Void) -> [String] {
        var f = Facts()
        f.now = 10_000
        change(&f)
        return LinkHealth.issues(f).map(\.id)
    }
    check(ids { _ in } == [], "nothing linked, nothing to say")
    check(ids { $0.sshPhones = ["iPhone"]; $0.phoneSeen = 9_000; $0.phonePaired = 8_000 } == [], "an iPhone that gets in is fine")
    check(ids { $0.sshPhones = ["iPhone"] } == [], "nor is one linked before this was tracked")
    check(ids { $0.blockedBy = "rules" } == [], "an SSH rule doesn't matter without an iPhone that uses SSH")
    check(ids { $0.sshPhones = ["iPhone"]; $0.blockedBy = "rules"; $0.ruleChanged = 5_000 } == ["ssh-rule"], "a rule that keeps it out is named")
    check(ids { $0.sshPhones = ["iPhone"]; $0.blockedBy = "rules"; $0.ruleChanged = 5_000; $0.phoneSeen = 4_000 } == ["ssh-rule"], "even if it worked before the rule")
    check(ids { $0.sshPhones = ["iPhone"]; $0.blockedBy = "rules"; $0.ruleChanged = 5_000; $0.phoneSeen = 6_000 } == [], "but not once it got in anyway")
    check(ids { $0.sshPhones = ["iPhone"]; $0.directPhones = ["iPhone"]; $0.blockedBy = "rules" } == [], "an iPhone linked directly doesn't need SSH")
    check(ids { $0.sshPhones = ["iPhone"]; $0.remoteLogin = false } == ["remote-login"], "Remote Login off is the cause")
    check(ids { $0.sshPhones = ["iPhone"]; $0.phonePaired = 9_990 } == [], "a new iPhone gets a moment to connect")
    check(ids { $0.sshPhones = ["iPhone"]; $0.phonePaired = 9_900 } == ["phone-silent"], "then its silence is said")
    check(ids { $0.directDown = "no Keychain" } == ["direct-listener"], "a dead listener is said")

    let hello = Hello(proto: 1, device: "d", name: "Dev", os: "linux", version: "1.0", clock: 0)
    func link(_ state: LinkState, held: Double = 0, alias: String = "sam@dev", paused: Bool = false) -> [String] {
        ids { $0.links = [.init(alias: alias, name: "Dev", state: state, since: $0.now - held)]; $0.paused = paused }
    }
    check(link(.live(hello), held: 9_000) == [] && link(.connecting, held: 9_000) == [], "a working link is fine")
    check(link(.offline(Date()), held: 9_000) == [] && link(.unresolved, held: 9_000) == [], "a computer that's off or away isn't a problem")
    check(link(.needsKeyAuth("")) == ["link:sam@dev:needs-key"], "one that turns this Mac away is")
    check(link(.needsKeyAuth(""), paused: true) == [], "but not while sync is paused")
    check(link(.refused) == [] && link(.refused, held: 200) == ["link:sam@dev:refused"], "SSH off there counts once it lasts")
    check(link(.refused, held: 9_000, alias: "direct:x") == [], "a direct link's computer is only closed")

    // One notification per problem, until it goes away and comes back.
    Platform.defaults.removeObject(forKey: "health.notified")
    defer { Platform.defaults.removeObject(forKey: "health.notified") }
    let health = LinkHealth()
    var told: [String] = []
    health.notify = { told += $0.map(\.id) }
    let issue = LinkIssue(id: "link:sam@dev:needs-key", title: "t", detail: "d", fix: .devices)
    health.update([issue]); health.update([issue])
    check(told == [issue.id], "a problem is told once")
    health.update([], connecting: ["sam@dev"])
    check(health.issues == [issue], "and stays on screen while its link tries again")
    LinkHealth().update([issue])
    let reopened = LinkHealth()
    reopened.notify = { told += $0.map(\.id) }
    reopened.update([issue])
    check(told.count == 1, "opening ClipBubble again doesn't repeat it")
    health.update([])
    health.update([issue])
    check(health.issues == [issue] && told.count == 2, "coming back after it was fixed does")
}
