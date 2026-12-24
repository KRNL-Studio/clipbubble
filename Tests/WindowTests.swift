import AppKit

func windowTests() {
    let prompt = MCP.setupPrompt(binary: "/Applications/ClipBubble.app/Contents/MacOS/ClipBubble")
    check(prompt.contains("--mcp") && prompt.contains("listing the available tool names") &&
          !prompt.contains("clipboard_history") && !prompt.contains("clipboard_get") && !prompt.contains("clipboard_set"),
          "the setup prompt verifies available tools without reading or changing clips")
    // An unordered panel receives no display frames. Its dismissal must still complete exactly once.
    // A busy main queue can outlive one run-loop pass, even after the fade deadline has elapsed.
    func waitForFade(_ ready: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !ready(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return ready()
    }

    let floating = FloatingPanel(size: NSSize(width: 64, height: 64), keyable: false)
    var finished = 0
    floating.fade.to(0, over: 0.025) { finished += 1 }
    let dismissed = waitForFade { finished > 0 }
    check(dismissed && !floating.isVisible && floating.alphaValue == 0 && finished == 1,
          "an inactive display cannot strand a fading panel")

    // Wait for the queue to service a later deadline before asserting that the cancelled work never ran.
    var staleDismissal = false
    var pastDeadline = false
    floating.fade.to(0, over: 0.025) { staleDismissal = true }
    floating.fade.to(1, over: 0)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { pastDeadline = true }
    let drained = waitForFade { pastDeadline }
    check(drained && floating.alphaValue == 1 && !staleDismissal && finished == 1,
          "restoring a panel cancels the previous dismissal deadline")

    let nav = AppNav()
    nav.page = .capture
    check(nav.page == .capture && AppPage.groups.flatMap(\.1).filter { $0 == nav.page }.count == 1,
          "the current page has exactly one selected tab in the rail")
    let glide = (-10...110).map { WindowGlide.progress(Double($0) / 100) }
    check(glide.first == 0 && glide.last == 1 && glide == glide.sorted(),
          "tile docking never overshoots the corner or reverses direction")

    let model = Model()
    let prior = try? Data(contentsOf: Mascots.settings)
    try? Data(#"{"mascot":"purple","other":42}"#.utf8).write(to: Mascots.settings)
    check(Mascots.active().kind == "mark" && Mascots.builtins.map(\.id) == ["krnl"],
          "retired faces migrate to the ClipBubble mark")
    Mascots.setActive("krnl")
    let kept = (try? Data(contentsOf: Mascots.settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    check(kept?["other"] as? Int == 42, "choosing a tile preserves other settings")
    if let prior { try? prior.write(to: Mascots.settings) }
    else { try? FileManager.default.removeItem(at: Mascots.settings) }
    var opened: [URL] = []
    model.openRedactionEditor = { opened.append($0) }
    var localImage = Clip(id: -1, kind: "file", text: "/tmp/example.png", file: nil, source: "Screenshot", created: Date())
    model.redact(localImage)
    localImage.remote = true
    model.redact(localImage)
    model.redact(Clip(id: -2, kind: "text", text: "/tmp/example.png", file: nil, source: "Notes", created: Date()))
    check(opened == [URL(fileURLWithPath: "/tmp/example.png")], "Redact opens local images only")
    let browser = HistoryBrowser(model: model)
    let now = Date()
    let prefix = "history_%_page"
    for i in 0..<501 {
        model.db.insertIfMissing(kind: "text", text: "\(prefix) \(i)", source: "Notes",
                                 hash: "window-page-\(i)", created: now.addingTimeInterval(-Double(i == 500 ? i : i / 3)))
    }
    model.db.insertIfMissing(kind: "text", text: "history_a_page decoy", source: "Notes",
                             hash: "window-page-percent-decoy", created: now)
    model.db.insertIfMissing(kind: "text", text: "historyA%Bpage decoy", source: "Notes",
                             hash: "window-page-underscore-decoy", created: now)
    browser.query = prefix
    check(browser.results.count == 501 && browser.clips.count < browser.results.count, "History counts all matches before loading the later pages")
    for _ in 0..<10 {
        if let last = browser.clips.last { browser.loadMore(after: last.id) }
    }
    let ids = browser.clips.map(\.id)
    check(ids.count == 501 && Set(ids).count == 501 && browser.clips.last?.text == "\(prefix) 500",
          "History loads every match once, even with tied timestamps")

    let selected = browser.clips.last
    browser.selection = selected?.id
    browser.reload()
    check(selected != nil && browser.selected == selected, "History keeps a selection on a later page when refreshed")

    model.pickClip = { _, _, _, done in done(false) }
    browser.copySelected()
    check(browser.copyFeedback == false, "History reports a failed clipboard write")
    model.pickClip = { _, _, _, done in done(true) }
    browser.copySelected()
    check(browser.copyFeedback == true, "History reports a successful clipboard write")

    model.historyChanged = { [weak browser] in browser?.reload() }
    if let selected { model.delete(selected) }
    check(browser.results.count == 500 && browser.selection == nil, "a panel deletion updates History and clears the selected clip")

    browser.filter = "shots"
    let shot = testHome.appendingPathComponent("\(prefix).png")
    model.db.insertIfMissing(kind: "file", text: shot.path, source: "Screenshot", hash: "window-shot", created: now)
    browser.reload()
    check(browser.results.count == 1 && browser.clips.first?.hash == "window-shot", "History counts source-filtered matches")

    historyRecycledIDTest(model)
    launchActivationTests()
    shotCardDragDismissTest()
    shotCardReplacementTest()
}

private func shotCardDragDismissTest() {
    let card = ShotCard()
    var hidden = 0
    card.onHidden = { hidden += 1 }
    let url = testHome.appendingPathComponent("shot-drag.png")
    card.show(url, beside: NSRect(x: offscreenX + 900, y: 20, width: 64, height: 64), in: NSRect(x: offscreenX, y: 0, width: 1000, height: 800))
    check(card.isVisible, "shot card appears for a new screenshot")
    card.state.dragStarted()
    card.state.hovered(false)
    check(card.isVisible && hidden == 0, "shot card stays visible while dragging")
    card.state.dragEnded(false)
    check(card.isVisible && hidden == 0, "cancelling a drag leaves the shot card visible")
    card.state.dragStarted()
    card.state.dragEnded(true)
    let deadline = Date().addingTimeInterval(0.6)
    while card.isVisible, Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    check(!card.isVisible && hidden == 1, "dropping a dragged screenshot hides the shot card immediately")
}

private func shotCardReplacementTest() {
    let card = ShotCard()
    let bubble = NSRect(x: offscreenX + 900, y: 20, width: 64, height: 64)
    let screen = NSRect(x: offscreenX, y: 0, width: 1000, height: 800)
    let first = testHome.appendingPathComponent("shot-first.png")
    let second = testHome.appendingPathComponent("shot-second.png")
    var hidden = 0
    card.onHidden = { hidden += 1 }
    defer { card.hide(animated: false) }

    card.show(first, beside: bubble, in: screen)
    card.state.dragStarted()
    let finishFirstDrag = card.state.dragEnded
    card.show(second, beside: bubble, in: screen)
    var redacting: URL?
    card.onRedact = { redacting = $0 }
    card.state.redact()
    check(redacting == second, "Redact on the card uses the latest screenshot")
    finishFirstDrag(true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    check(card.isVisible && card.state.url == second && hidden == 0, "an older drag cannot dismiss the replacement shot card")

    card.hide()
    card.show(first, beside: bubble, in: screen)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    check(card.isVisible && card.state.url == first && hidden == 0, "an older fade-out cannot dismiss the replacement shot card")

    // A spurious hover-exit when the pointer was never on the card must not shorten its lifetime.
    card.state.hovered(false)
    RunLoop.main.run(until: Date().addingTimeInterval(2.8))
    check(card.isVisible && card.state.url == first && hidden == 0, "a spurious hover-exit does not dismiss a newly shown shot card early")
}

private func historyRecycledIDTest(_ model: Model) {
    let browser = HistoryBrowser(model: model)
    let prefix = "history recycled fixture"
    let now = Date()
    for i in 0..<102 {
        model.db.insertIfMissing(kind: "text", text: "\(prefix) \(i)", source: "Notes", hash: "recycled-\(i)",
                                 created: now.addingTimeInterval(-Double(i)))
    }
    browser.filter = "text"
    browser.query = prefix
    let removed = model.db.clip(hash: "recycled-101")
    check(browser.results.count == 102 && browser.clips.count == 100 && removed != nil, "the recycled ID fixture starts beyond the first page")
    if let removed { model.db.delete(id: removed.id) }
    model.db.insertIfMissing(kind: "text", text: "unrelated replacement", source: "Notes", hash: "recycled-decoy",
                             created: now.addingTimeInterval(-101))
    let replacement = model.db.clip(hash: "recycled-decoy")
    check(replacement != nil && replacement?.id == removed?.id, "SQLite reuses the unloaded row's ID")
    if let boundary = browser.clips.last { browser.loadMore(after: boundary.id) }
    check(browser.results.count == 101 && browser.clips.count == 101 && browser.clips.last?.hash == "recycled-100",
          "the next page includes the remaining match and excludes the recycled ID's unrelated clip")
}

private func launchActivationTests() {
    check(!AppDelegate.shouldOpenWindowOnLaunch(needsSetup: false, isOpenApplicationEvent: true,
                                                isLoginItem: false, isHidden: false, arguments: []),
          "returning users stay quietly in the background on launch (bubble only, no focus steal)")
    check(AppDelegate.shouldOpenWindowOnLaunch(needsSetup: true, isOpenApplicationEvent: true,
                                               isLoginItem: false, isHidden: false, arguments: []),
          "first-run setup opens on a normal interactive launch")
    check(!AppDelegate.shouldOpenWindowOnLaunch(needsSetup: true, isOpenApplicationEvent: true,
                                                isLoginItem: true, isHidden: false, arguments: []),
          "login-item launches never steal focus")
    check(!AppDelegate.shouldOpenWindowOnLaunch(needsSetup: true, isOpenApplicationEvent: true,
                                                isLoginItem: false, isHidden: true, arguments: []),
          "hidden launches never steal focus")
    check(!AppDelegate.shouldOpenWindowOnLaunch(needsSetup: true, isOpenApplicationEvent: true,
                                                isLoginItem: false, isHidden: false, arguments: ["--background"]),
          "--background launches never steal focus")
    check(!AppDelegate.shouldOpenWindowOnLaunch(needsSetup: true, isOpenApplicationEvent: true,
                                                isLoginItem: false, isHidden: false, arguments: [Updater.relaunchArgument]),
          "updater relaunches never steal focus")
}
