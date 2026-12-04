import Foundation

/// TestFlight is Pro from the first frame, in the app and in its extensions, and only a purchase outlives it.
func tierTests() {
    let app = URL(fileURLWithPath: "/private/var/containers/Bundle/Application/X/ClipBubble.app")
    let keyboard = app.appendingPathComponent("PlugIns/ClipBubbleKeyboard.appex")
    let share = app.appendingPathComponent("PlugIns/ClipBubbleShare.appex")
    require(Tier.containingApp(of: app).path == app.path, "the app is its own containing app")
    require(Tier.containingApp(of: keyboard).path == app.path, "the keyboard finds the app it ships in")
    require(Tier.containingApp(of: share).path == app.path, "the share extension finds the app it ships in")
    let loose = URL(fileURLWithPath: "/tmp/Loose.appex")
    require(Tier.containingApp(of: loose).path == loose.path, "an extension outside PlugIns is left alone")

    let sandbox = app.appendingPathComponent("StoreKit/sandboxReceipt")
    let production = app.appendingPathComponent("StoreKit/receipt")
    let profile = app.appendingPathComponent("embedded.mobileprovision")
    func beta(_ receipts: [URL], _ files: Set<URL>) -> Bool {
        Tier.isTestFlight(app: app, receipts: receipts) { files.contains($0) }
    }
    require(beta([sandbox], []), "a sandbox receipt without a profile is TestFlight")
    require(beta([keyboard.appendingPathComponent("StoreKit/sandboxReceipt")], []), "an extension's own sandbox receipt counts")
    require(beta([production], [sandbox]), "a sandbox receipt on disk counts even if the URL says otherwise")
    require(!beta([production], []), "an App Store install isn't TestFlight")
    require(!beta([], []), "no receipt isn't TestFlight")
    require(!beta([sandbox], [profile]), "development and ad hoc builds carry a profile, so they aren't TestFlight")

    require(Tier.resolve(forced: nil, beta: true, stored: false), "TestFlight is Pro before the App Store answers")
    require(Tier.resolve(forced: nil, beta: true, stored: true), "TestFlight stays Pro once stored")
    require(Tier.resolve(forced: nil, beta: false, stored: true), "a stored purchase is Pro")
    require(!Tier.resolve(forced: nil, beta: false, stored: false), "nothing bought is free")
    require(!Tier.resolve(forced: false, beta: true, stored: true), "-pro NO shows the free tier, even in a beta")
    require(Tier.resolve(forced: true, beta: false, stored: false), "-pro YES forces Pro")

    let defaults = Platform.defaults
    defer { Tier.store(false, source: nil) }
    Tier.store(true, source: .beta)
    require(defaults.bool(forKey: "pro.unlocked") && Tier.storedSource == .beta, "the app stores a TestFlight grant for its extensions")
    require(Tier.unlocked && Tier.sinceHours == nil, "a stored grant unlocks the whole week")
    Tier.store(false, source: .purchase)
    require(Tier.storedSource == nil, "locking forgets why it was on")
    require(Tier.unlocked == Tier.isBeta, "with nothing stored, only TestFlight unlocks")
    require(Tier.sinceHours == (Tier.isBeta ? nil : Tier.freeHours), "the free tier reaches back 24 hours")
}
