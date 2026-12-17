import AppKit
import ObjectiveC

/// Where test windows go: past the right edge of every real display.
let offscreenX = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 4000

/// Visible windows found on a real display during the run.
private(set) var strayWindows: Set<String> = []

private extension NSWindow {
    func park() {
        guard NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { return }
        setFrameOrigin(NSPoint(x: offscreenX, y: frame.minY))
    }

    // Exchanged with AppKit's own, so each one calls the original.
    @objc func testOrderFrontRegardless() { park(); testOrderFrontRegardless() }
    @objc func testOrderFront(_ sender: Any?) { park(); testOrderFront(sender) }
    @objc func testMakeKeyAndOrderFront(_ sender: Any?) { park(); testMakeKeyAndOrderFront(sender) }
    /// AppKit pulls titled windows back onto a display.
    @objc func testConstrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

private extension NSApplication {
    @objc func testActivate(ignoringOtherApps: Bool) {}
    @objc func testSetActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        testSetActivationPolicy(policy == .regular ? .accessory : policy)
    }
}

/// The suite opens the app's real windows. Whoever is using the Mac shouldn't see them, find a Dock icon or lose
/// keyboard focus.
func keepTestsOffscreen() {
    func exchange(_ type: AnyClass, _ original: Selector, _ test: Selector) {
        method_exchangeImplementations(class_getInstanceMethod(type, original)!, class_getInstanceMethod(type, test)!)
    }
    exchange(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.testOrderFrontRegardless))
    exchange(NSWindow.self, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.testOrderFront(_:)))
    exchange(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.testMakeKeyAndOrderFront(_:)))
    exchange(NSWindow.self, #selector(NSWindow.constrainFrameRect(_:to:)), #selector(NSWindow.testConstrainFrameRect(_:to:)))
    exchange(NSApplication.self, #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.testActivate(ignoringOtherApps:)))
    exchange(NSApplication.self, #selector(NSApplication.setActivationPolicy(_:)), #selector(NSApplication.testSetActivationPolicy(_:)))

    // A window already open can still be moved onto a display.
    let watch = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
        let real = NSScreen.screens.map(\.frame)
        for w in NSApplication.shared.windows where w.isVisible && real.contains(where: { $0.intersects(w.frame) }) {
            strayWindows.insert("\(type(of: w))")
        }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), watch, .commonModes)
}
