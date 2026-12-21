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

func check(_ ok: @autoclosure () -> Bool, _ what: String, file: String = #fileID, line: Int = #line) {
    ran += 1
    if !ok() { failures += 1; print("FAIL \(file):\(line) \(what)") }
}

if CommandLine.arguments.contains("--write-fixtures") {
    writeFixtures(to: URL(fileURLWithPath: CommandLine.arguments.last!))
    exit(0)
}
if ProcessInfo.processInfo.environment["CLIPBUBBLE_CHILD"] == "direct" { runDirectChild() }
if child { runChild() }

Tier.set(true) // Plan-specific cases run in proTests().
syncTests()
storeTests()
linkTests()
directTests()
boundaryTests()
sweepTests()
pairingTests()
linkHealthTests()
peerTests()
updaterTests()
syncBadgeTests()
shortcutTests()
// Exercise the startup sweep before any drag creates a handoff.
do { try editorHandoffIsolation() }
catch { check(false, "handoff fixtures: \(error)") }
oneShotTests()
boardTests()
bubbleTests()
polishTests()
polishRenderFixtureTests()
polishEditorTests()
redactPickTests()
windowTests()
guiInstanceLockTests()
folderWatcherTests()
screencaptureTests()
onboardingTests()
proTests()
// The quit checks permanently close this process's handoffs.
do { try editorHandoffQuit() }
catch { check(false, "handoff quit fixtures: \(error)") }

check(strayWindows.isEmpty, "no test window reached a real display: \(strayWindows.sorted())")
try? FileManager.default.removeItem(at: testHome)
print("\(ran) checks, \(failures) failed")
exit(failures == 0 ? 0 : 1)
