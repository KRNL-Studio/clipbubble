import Foundation

/// What free ClipBubble shows: one computer and the last day of history. Pro (a one-time purchase) shows everything
/// kept. The app checks the purchase and writes it here; the keyboard and share sheet read it.
///
/// TestFlight builds are always Pro. That's decided synchronously from the install itself (`isBeta`), in the app and
/// in both extensions, so a tester never sees the free tier: not for a moment at launch, not offline, and not in the
/// keyboard before the app has been opened.
enum Tier {
    static let freeHours: Double = 24
    static let freeComputers = 1

    /// Why Pro is on.
    enum Source: String {
        /// Bought, or shared through Family Sharing.
        case purchase
        /// A TestFlight build: testers get everything.
        case beta
        /// Downloaded before Pro existed.
        case early
    }

    private static let key = "pro.unlocked"
    private static let sourceKey = "pro.source"

    static var unlocked: Bool {
        resolve(forced: forced, beta: isBeta, stored: Platform.defaults.bool(forKey: key))
    }

    /// Why Pro is on, or nil when it isn't.
    static var source: Source? {
        guard unlocked else { return nil }
        // `-pro YES` and `-demo YES` look like a purchase, as in App Store screenshots.
        if forced != nil { return .purchase }
        return isBeta ? .beta : storedSource ?? .purchase
    }

    /// What the app last confirmed with the App Store, for the extensions, which can't ask.
    static func store(_ on: Bool, source: Source?) {
        Platform.defaults.set(on, forKey: key)
        if on, let source { Platform.defaults.set(source.rawValue, forKey: sourceKey) } else { Platform.defaults.removeObject(forKey: sourceKey) }
    }

    /// How far back lists reach: nil is everything kept.
    static var sinceHours: Double? { unlocked ? nil : freeHours }

    /// Why the app last stored Pro as on.
    static var storedSource: Source? { Platform.defaults.string(forKey: sourceKey).flatMap(Source.init) }

    /// `-pro YES`, `-pro NO` or `-demo YES` in a debug build of the app. Launch arguments reach only the app, which
    /// stores the answer for the extensions.
    static var forced: Bool? {
        #if DEBUG
        let args = UserDefaults.standard
        if args.object(forKey: "pro") != nil { return args.bool(forKey: "pro") }
        if args.bool(forKey: "demo") { return true }
        #endif
        return nil
    }

    /// The order things win in: a debug override, then TestFlight, then what the app last confirmed. The app clears
    /// a TestFlight grant when the App Store build is installed over a beta (see `Pro`), so only a purchase carries on.
    static func resolve(forced: Bool?, beta: Bool, stored: Bool) -> Bool {
        if let forced { return forced }
        return beta || stored
    }

    /// Whether this is a TestFlight install, worked out once without asking the App Store, so it holds offline and in
    /// the extensions. `-testflight YES` tries it in a debug build.
    static let isBeta: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "testflight")
        #elseif targetEnvironment(simulator)
        return false
        #else
        let main = Bundle.main
        let app = containingApp(of: main.bundleURL)
        let receipts = [main.appStoreReceiptURL, app == main.bundleURL ? nil : Bundle(url: app)?.appStoreReceiptURL]
        return isTestFlight(app: app, receipts: receipts.compactMap { $0 }) { FileManager.default.fileExists(atPath: $0.path) }
        #endif
    }()

    /// The app a keyboard or share extension ships inside: ClipBubble.app/PlugIns/Name.appex → ClipBubble.app.
    static func containingApp(of bundle: URL) -> URL {
        guard bundle.pathExtension == "appex" else { return bundle }
        let plugIns = bundle.deletingLastPathComponent()
        let app = plugIns.deletingLastPathComponent()
        return plugIns.lastPathComponent == "PlugIns" && app.pathExtension == "app" ? app : bundle
    }

    /// TestFlight installs carry a sandbox receipt and, unlike development and ad hoc builds that also use the sandbox,
    /// no provisioning profile: they're signed for distribution like the App Store build.
    static func isTestFlight(app: URL, receipts: [URL], exists: (URL) -> Bool) -> Bool {
        let sandbox = receipts.contains { $0.lastPathComponent == "sandboxReceipt" }
            || exists(app.appendingPathComponent("StoreKit/sandboxReceipt"))
        return sandbox && !exists(app.appendingPathComponent("embedded.mobileprovision"))
    }
}
