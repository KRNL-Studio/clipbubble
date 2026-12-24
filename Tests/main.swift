import Foundation

isolateTestDefaults()
keepTestsOffscreen()
signal(SIGPIPE, SIG_IGN)
let child = ProcessInfo.processInfo.environment["CLIPBUBBLE_CHILD"] != nil
// Every test gets throwaway data: point Paths at a temp folder before anything touches it.
let testHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appendingPathComponent("clipbubble-tests-\(getpid())")
if !child {
    try? FileManager.default.removeItem(at: testHome)
    setenv("CLIPBUBBLE_HOME", testHome.path, 1)
    setenv("CLIPBUBBLE_DOWNLOADS", testHome.appendingPathComponent("Downloads").path, 1)
}

var failures = 0
var ran = 0

/// `what` is only put together when the check fails, so it says how things were then.
func check(_ ok: @autoclosure () -> Bool, _ what: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
    ran += 1
    if !ok() { failures += 1; print("FAIL \(file):\(line) \(what())") }
}

if CommandLine.arguments.contains("--write-fixtures") {
    writeFixtures(to: URL(fileURLWithPath: CommandLine.arguments.last!))
    exit(0)
}
if ProcessInfo.processInfo.environment["CLIPBUBBLE_CHILD"] == "direct" { runDirectChild() }
if child { runChild() }

Tier.set(true) // Plan-specific cases run in proTests().
/// In the order one process runs them. Each process has its own data folder and defaults, so `tests.sh` spreads
/// them over a few: name groups to run only those, or `--groups` to list them.
let groups: [(name: String, run: () -> Void)] = [
    ("sync", syncTests), ("store", storeTests), ("search", searchTests), ("scrub", scrubTests), ("undo", undoTests), ("pictures", pictureTests), ("capture", captureTests), ("paste-through", pasteThroughTests), ("link", linkTests), ("direct", directTests),
    ("boundary", boundaryTests), ("sweep", sweepTests), ("pairing", pairingTests), ("health", linkHealthTests),
    ("peer", peerTests), ("updater", updaterTests), ("badge", syncBadgeTests), ("shortcut", shortcutTests),
    // Exercise the startup sweep before any drag creates a handoff.
    ("handoff", {
        do { try editorHandoffIsolation() }
        catch { check(false, "handoff fixtures: \(error)") }
    }),
    ("oneshot", oneShotTests), ("board", boardTests), ("bubble", bubbleTests), ("bubble-use", bubbleUseTests),
    ("bubble-shots", bubbleShotTests), ("bubble-picks", bubblePickTests), ("polish", polishTests), ("looks", lookTests),
    ("fixtures", polishRenderFixtureTests), ("editor", polishEditorTests), ("redact", redactPickTests),
    ("window", windowTests), ("lock", guiInstanceLockTests), ("folder", folderWatcherTests),
    ("screencapture", screencaptureTests), ("onboarding", onboardingTests), ("pro", proTests),
    // The quit checks permanently close this process's handoffs.
    ("quit", {
        do { try editorHandoffQuit() }
        catch { check(false, "handoff quit fixtures: \(error)") }
    }),
]
let wanted = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
if CommandLine.arguments.contains("--groups") { print(groups.map(\.name).joined(separator: "\n")); exit(0) }
let unknown = wanted.filter { name in !groups.contains { $0.name == name } }
guard unknown.isEmpty else { print("Unknown test groups: \(unknown.joined(separator: ", "))"); exit(2) }
for group in groups where wanted.isEmpty || wanted.contains(group.name) {
    let began = Date()
    group.run()
    if CommandLine.arguments.contains("--times") { print(String(format: "%6.1fs  %@", Date().timeIntervalSince(began), group.name)) }
}

check(strayWindows.isEmpty, "no test window reached a real display: \(strayWindows.sorted())")
try? FileManager.default.removeItem(at: testHome)
print("\(ran) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
