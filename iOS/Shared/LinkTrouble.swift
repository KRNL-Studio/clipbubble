import Foundation

/// A computer that isn't syncing and won't start again by itself: what the banner above your computers says.
struct LinkTrouble: Equatable, Identifiable {
    let alias: String
    let title: String
    let detail: String
    /// Linking again is the fix. Otherwise it's something on the computer, and then another try.
    let relink: Bool
    var id: String { alias }

    /// A computer can be asleep or away this long before it's worth a warning.
    static let quiet: Double = 24 * 3600

    /// `lastLive` is when this link last worked, or 0 if it never has. Nil when there's nothing to say.
    static func find(alias: String, name: String, state: LinkState, lastLive: Double, now: Double) -> LinkTrouble? {
        if state.ok || state == .connecting { return nil }
        let title = "\(name) isn't syncing"
        if !state.transient {
            return LinkTrouble(alias: alias, title: title, detail: explain(state, alias: alias), relink: state.relinks)
        }
        guard now - lastLive > quiet else { return nil }
        let last = lastLive > 0
            ? "Last synced \(Date(timeIntervalSince1970: lastLive).formatted(date: .abbreviated, time: .omitted)). " : "It hasn't synced yet. "
        return LinkTrouble(alias: alias, title: title, detail: last + explain(state, alias: alias), relink: false)
    }

    /// Why, and what to do, in full sentences.
    static func explain(_ state: LinkState, alias: String) -> String {
        switch state {
        case .needsKeyAuth where !DirectPeers.isDirect(alias):
            return "The computer turned this iPhone away. Its SSH settings may not allow this network, or the link was removed there. Link it again from Nearby Computers or its QR code, which don't use SSH."
        case .offline, .connecting:
            return "Make sure the computer is awake with ClipBubble open, and on the same Wi-Fi as this iPhone."
        default:
            let text = state.phoneText(for: alias)
            return text.hasSuffix("?") ? text : text + "."
        }
    }
}

private extension LinkState {
    var relinks: Bool {
        switch self {
        case .needsKeyAuth, .unknownHost, .hostKeyChanged: return true
        default: return false
        }
    }
}

extension Pairing {
    /// The SSH links in `hosts` that reach the computer now linked directly, which they'd only compete with. The
    /// computer's own ID or .local name settles it. An IP address can have moved to another computer, so it counts only
    /// for a link that isn't working and has the same name.
    static func sshLinks(to id: String, addresses: [String], name: String, in hosts: [String], statuses: [String: LinkState]) -> [String] {
        let found = Set(addresses.map { $0.lowercased() })
        return hosts.filter { alias in
            guard !DirectPeers.isDirect(alias), let target = SSHTarget(alias) else { return false }
            if case .live(let h)? = statuses[alias] { return h.device == id }
            let shared = found.intersection(([target.host] + Addresses.all(for: alias)).map { $0.lowercased() })
            return shared.contains { $0.hasSuffix(".local") } || (!shared.isEmpty && isNamed(name, alias))
        }
    }

    /// The one free link can be replaced by a direct link to the computer of the same name. Nearby computers don't give
    /// their addresses until they're linked, so the name is all there is to go by.
    static func replaces(_ name: String, in hosts: [String], statuses: [String: LinkState]) -> [String] {
        hosts.filter { !DirectPeers.isDirect($0) && statuses[$0]?.ok != true && isNamed(name, $0) }
    }

    private static func isNamed(_ name: String, _ alias: String) -> Bool {
        func plain(_ s: String) -> String {
            let s = s.lowercased()
            return (s.hasSuffix(".local") ? String(s.dropLast(6)) : s).filter { $0.isLetter || $0.isNumber }
        }
        return plain(displayName(for: alias)) == plain(name)
    }
}
