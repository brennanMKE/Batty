// TabChipRenderingTests.swift

import XCTest

/// Tab chip rendering regression suite for [[0164]].
///
/// Asserts chip uniqueness and basic structure. Frame-based assertions
/// (chip overflow, add-button reachability) use the accessibility frame
/// API and require a running, visible app window.
nonisolated final class TabChipRenderingTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Per-tab title uniqueness — would catch [[0050]]

    /// Three sessions with distinct names produce three distinct session rows.
    /// (The tab chip uniqueness test mirrors this for tabs.)
    @MainActor
    func testThreeSessionsHaveDistinctRowIdentifiers() throws {
        // [[0050]]: chips all showed same user@host — verify per-entity identity.
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "renameSession", "from": "Session 1", "to": "Alpha"],
            ["intent": "createSession", "name": "Beta"],
            ["intent": "createSession", "name": "Gamma"]
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let alpha = BattyUITestHarness.sessionRow(named: "Alpha", in: app)
        let beta = BattyUITestHarness.sessionRow(named: "Beta", in: app)
        let gamma = BattyUITestHarness.sessionRow(named: "Gamma", in: app)

        XCTAssertTrue(alpha.waitForExistence(timeout: 5), "Alpha row must exist")
        XCTAssertTrue(beta.waitForExistence(timeout: 5), "Beta row must exist")
        XCTAssertTrue(gamma.waitForExistence(timeout: 5), "Gamma row must exist")
    }

    /// Two tabs renamed to different names produce distinct chip identifiers.
    @MainActor
    func testTwoRenamedTabsHaveDistinctChipIdentifiers() throws {
        // [[0050]] regression: if chip identifiers collide, assertion fails.
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "renameActiveTab", "to": "TabAlpha"],
            ["intent": "createTab"],
            ["intent": "renameActiveTab", "to": "TabBeta"]
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let chipAlpha = app.descendants(matching: .any)
            .matching(identifier: "tab-chip.TabAlpha").firstMatch
        let chipBeta = app.descendants(matching: .any)
            .matching(identifier: "tab-chip.TabBeta").firstMatch

        XCTAssertTrue(chipAlpha.waitForExistence(timeout: 5),
                      "tab-chip.TabAlpha must exist ([[0050]] regression)")
        XCTAssertTrue(chipBeta.waitForExistence(timeout: 5),
                      "tab-chip.TabBeta must exist ([[0050]] regression)")
    }

    // MARK: - Tab bar stays inside pane bounds — would catch [[0047]]

    /// Tab bar frame width must not exceed its pane's terminal frame width.
    @MainActor
    func testTabBarWidthDoesNotExceedPaneWidth() throws {
        // [[0047]]: tab bar contents rendered past the pane's trailing edge.
        let app = BattyUITestHarness.launchBatty(script: [
            ["intent": "renameActiveTab", "to": "T1"],
            ["intent": "createTab"],
            ["intent": "renameActiveTab", "to": "T2"],
            ["intent": "createTab"],
            ["intent": "renameActiveTab", "to": "T3"]
        ])
        defer { app.terminate() }

        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let tabBars = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tab-bar.'"))
        let panes = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))

        XCTAssertTrue(waitFor({ tabBars.count >= 1 && panes.count >= 1 }, timeout: 10))

        let tabBarFrame = tabBars.element(boundBy: 0).frame
        let paneFrame = panes.element(boundBy: 0).frame

        XCTAssertLessThanOrEqual(
            tabBarFrame.maxX, paneFrame.maxX + 2,
            "Tab bar trailing edge must not exceed pane trailing edge ([[0047]] regression)"
        )
    }

    // MARK: - Header controls stay inside a narrow terminal pane (#0460)

    @MainActor
    func testNarrowTerminalPaneHeaderControlsStayInsidePane() throws {
        try assertNarrowPaneControlsInside(extraTabs: 0)
    }

    @MainActor
    func testNarrowTerminalPaneHeaderControlsStayInsidePaneWithThreeTabs() throws {
        try assertNarrowPaneControlsInside(extraTabs: 2)
    }

    @MainActor
    private func assertNarrowPaneControlsInside(extraTabs: Int) throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        for _ in 0..<extraTabs { app.typeKey("t", modifierFlags: [.command]) }
        app.typeKey("d", modifierFlags: [.command])

        let panes = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))
        XCTAssertTrue(waitFor({ panes.count >= 2 }, timeout: 10), "Expected two panes after Cmd-D")
        let ordered = panes.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
        let left = ordered[0]
        let right = ordered[1]
        XCTAssertTrue(left.waitForExistence(timeout: 5))

        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY))
        }
        let y = left.frame.midY
        let targetX = left.frame.minX + 300
        for offset in stride(from: CGFloat(-1), through: 11, by: 2) {
            let dividerX = (left.frame.maxX + right.frame.minX) / 2 + offset
            point(dividerX, y).press(forDuration: 0.1, thenDragTo: point(targetX, y))
            if waitFor({ left.frame.width < 340 }, timeout: 2) { break }
        }
        XCTAssertLessThan(left.frame.width, 340, "the Split divider did not move; the pane is not narrow")

        let paneID = String(left.identifier.dropFirst("pane-terminal.".count))
        let handle = BattyScreen.element("pane-drag-handle.\(paneID)", in: app)
        let eye = BattyScreen.element("pane-eye-button.\(paneID)", in: app)
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "drag handle must exist")
        XCTAssertTrue(eye.waitForExistence(timeout: 5), "eye button must exist")
        XCTAssertTrue(handle.isHittable, "drag handle must be hittable")
        XCTAssertTrue(eye.isHittable, "eye button must be hittable")
        XCTAssertLessThanOrEqual(handle.frame.maxX, left.frame.maxX, "drag handle clipped by the pane edge (#0460)")
        XCTAssertLessThanOrEqual(eye.frame.maxX, left.frame.maxX, "eye button clipped by the pane edge (#0460)")

        let plus = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'New tab'"))
            .allElementsBoundByIndex
            .first { $0.frame.minX >= left.frame.minX && $0.frame.midX <= left.frame.maxX }
        let plusButton = try XCTUnwrap(plus, "the left pane's New tab button must exist")
        XCTAssertLessThanOrEqual(plusButton.frame.maxX, left.frame.maxX, "New tab button clipped by the pane edge (#0460)")
    }

    /// UI-test launches have the Remote Terminals opt-in off, so an
    /// Option-click on the Tab bar's + is a plain New Tab (#0852).
    @MainActor
    func testOptionClickPlusCreatesNewTabWhileRemoteTerminalsOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let chips = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tab-chip.'"))
        XCTAssertTrue(waitFor({ chips.count >= 1 }, timeout: 5))
        let before = chips.count
        let plus = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'New tab'")).firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 5), "the New tab button must exist")

        XCUIElement.perform(withKeyModifiers: .option) { plus.click() }

        XCTAssertTrue(waitFor({ chips.count > before }, timeout: 5), "Option-click on + must add a Tab while Remote Terminals is off")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "remote-terminal-sheet").firstMatch.exists)
    }

    /// Right-clicking the Tab bar's + shows no context menu while Remote
    /// Terminals is off (#0860).
    @MainActor
    func testRightClickPlusShowsNoMenuWhileRemoteTerminalsOff() throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let plus = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'New tab'")).firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 5), "the New tab button must exist")

        plus.rightClick()

        for identifier in ["tab-bar-plus.newTab", "tab-bar-plus.createRemoteTerminal"] {
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: identifier).firstMatch.waitForExistence(timeout: 1),
                           "\(identifier) must not appear with Remote Terminals off")
        }
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: - Home dir tab shows "~" by default — [[0142]] default case

    /// A fresh tab (likely at $HOME) shows a non-empty chip title.
    @MainActor
    func testDefaultTabHasNonEmptyChipTitle() throws {
        // [[0142]]: verify the home-dir "~" default renders as a valid chip identifier.
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let chips = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tab-chip.'"))
        XCTAssertTrue(waitFor({ chips.count >= 1 }, timeout: 5),
                      "At least one tab chip must be visible on cold launch")

        for i in 0..<chips.count {
            let id = chips.element(boundBy: i).identifier
            XCTAssertTrue(id.count > "tab-chip.".count,
                          "Chip identifier must not be empty (tab-chip. only)")
        }
    }
}

extension TabChipRenderingTests {

    /// An OSC 2 title in an idle, unfocused Pane renames its chip with no
    /// input to trigger a re-render (#0563).
    @MainActor
    func testOSCTitleRenamesAnIdlePaneChipWithoutInteraction() throws {
        let scratch = try BattyCLI.makeScratchDirectory()
        let (app, _, initial) = try BattyCLI.launchConnected(from: Self.self)
        defer { app.terminate() }

        let session = try XCTUnwrap(initial.selectedSession)
        let original = session.focusedPaneID
        let gate = BattyUITestHarness.sentinelPath(named: "title-gate")
        let titled = BattyUITestHarness.sentinelPath(named: "title-set")
        let dir = scratch.path
        let script = try BattyCLI.makeScript(
            in: scratch,
            named: "title.sh",
            body: "printf '\\033]7;file://%s%s\\a' \"$(hostname)\" \(BattyCLI.shellQuoted(dir)); while [ ! -e \(BattyCLI.shellQuoted(gate)) ]; do sleep 0.1; done; printf '\\033]2;claude\\a'; touch \(BattyCLI.shellQuoted(titled)); exec sleep 600"
        )
        BattyCLI.runExpectingSuccess(["pane", "split", "-h", "--pane", original.uuidString, "--command", script])
        BattyCLI.runExpectingSuccess(["pane", "focus", original.uuidString])
        _ = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(session.id)?.focusedPaneID == original }, "focus did not return to the first Pane")

        XCTAssertTrue(
            BattyScreen.element("tab-chip.\(scratch.lastPathComponent)", in: app).waitForExistence(timeout: 15),
            "the split Pane's chip never showed the reported directory"
        )

        XCTAssertTrue(FileManager.default.createFile(atPath: gate, contents: nil))
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: titled, timeout: 15), "the script never set the title")

        XCTAssertTrue(
            BattyScreen.element("tab-chip.Claude Code", in: app).waitForExistence(timeout: 10),
            "an OSC 2 title in an idle Pane must rename its chip without interaction"
        )
    }
}

// MARK: - One element per chip, scrolling and dragging (#1015)

extension TabChipRenderingTests {

    /// Launches with one Tab per title in the focused Pane, the last one active.
    @MainActor
    private func launch(tabs titles: [String], inSplit: Bool = false) -> XCUIApplication {
        var script: [[String: Any]] = inSplit ? [["intent": "splitHorizontal"]] : []
        for (index, title) in titles.enumerated() {
            if index > 0 { script.append(["intent": "createTab"]) }
            script.append(["intent": "renameActiveTab", "to": title])
        }
        let app = BattyUITestHarness.launchBatty(script: script)
        XCTAssertNil(BattyUITestHarness.waitForDriverErrors(), "Driver script failed")
        for title in titles {
            XCTAssertTrue(BattyUITestHarness.tabChip(named: title, in: app).waitForExistence(timeout: 10), "no chip for \(title)")
        }
        return app
    }

    /// The rightmost Pane's terminal and Tab bar. The bar's own frame is no
    /// guide to what is visible: beside the Sidebar its scroll view extends
    /// underneath it.
    @MainActor
    private func rightmostPane(in app: XCUIApplication) throws -> (terminal: XCUIElement, bar: XCUIElement) {
        let anchor = try XCTUnwrap(
            BattyScreen.elements(withPrefix: "pane-terminal.", in: app).max { $0.frame.minX < $1.frame.minX }
        )
        let paneID = anchor.identifier.dropFirst("pane-terminal.".count)
        return (BattyScreen.element("pane-terminal.\(paneID)", in: app), BattyScreen.element("tab-bar.\(paneID)", in: app))
    }

    @MainActor
    private func plus(in bar: XCUIElement) -> XCUIElement {
        bar.descendants(matching: .any).matching(NSPredicate(format: "label == 'New tab'")).firstMatch
    }

    @MainActor
    private func order(of titles: [String], in app: XCUIApplication) -> [String] {
        titles
            .map { ($0, BattyUITestHarness.tabChip(named: $0, in: app).frame.minX) }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    private static let overflowTitles = (1...14).map { String(format: "T%02d", $0) }

    /// The bar's scrolling part runs from the Pane's leading edge to the + button.
    @MainActor
    private func isInView(_ title: String, _ pane: (terminal: XCUIElement, bar: XCUIElement), in app: XCUIApplication) -> Bool {
        let chip = BattyUITestHarness.tabChip(named: title, in: app).frame
        return chip.width > 0 && chip.minX >= pane.terminal.frame.minX - 1 && chip.maxX <= plus(in: pane.bar).frame.minX + 1
    }

    @MainActor
    private func frames(_ pane: (terminal: XCUIElement, bar: XCUIElement), in app: XCUIApplication) -> String {
        let chips = BattyScreen.elements(withPrefix: "tab-chip.T", in: app).map { "\($0.identifier) \($0.frame)" }
        return "Pane \(pane.terminal.frame), + \(plus(in: pane.bar).frame), \(chips.joined(separator: ", "))"
    }

    @MainActor
    func testEachTabIsOneChipElementWithItsOwnValue() throws {
        let titles = ["Alpha", "Bravo", "Charlie"]
        let app = launch(tabs: titles)
        defer { app.terminate() }

        let chips = BattyScreen.elements(withPrefix: "tab-chip.", in: app)
        XCTAssertEqual(chips.map(\.identifier).sorted(), titles.map { "tab-chip.\($0)" })
        for title in titles {
            let chip = BattyUITestHarness.tabChip(named: title, in: app)
            XCTAssertEqual(chip.label, title)
            XCTAssertEqual(chip.value as? String, title == "Charlie" ? "active" : "inactive", title)
        }

        BattyUITestHarness.tabChip(named: "Alpha", in: app).click()
        XCTAssertTrue(waitFor({
            titles.allSatisfy {
                BattyUITestHarness.tabChip(named: $0, in: app).value as? String == ($0 == "Alpha" ? "active" : "inactive")
            }
        }), "clicking Alpha did not make it the only active chip")
    }

    @MainActor
    func testSelectingAnOffscreenTabScrollsItIntoView() throws {
        let titles = Self.overflowTitles
        let app = launch(tabs: titles)
        defer { app.terminate() }
        let pane = try rightmostPane(in: app)

        XCTAssertTrue(waitFor({ self.isInView("T14", pane, in: app) }), "the active last Tab is out of view: \(frames(pane, in: app))")
        XCTAssertFalse(isInView("T01", pane, in: app), "the Tabs all fit, so nothing here tests scrolling")

        // Show Next Tab wraps from the last Tab to the first.
        app.typeKey("]", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({ self.isInView("T01", pane, in: app) }), "selecting the first Tab did not scroll it into view: \(frames(pane, in: app))")
        XCTAssertFalse(isInView("T14", pane, in: app))
        XCTAssertTrue(plus(in: pane.bar).isHittable, "+ must stay hittable while the bar overflows")

        app.typeKey("[", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({ self.isInView("T14", pane, in: app) }), "selecting the last Tab did not scroll it into view: \(frames(pane, in: app))")
        XCTAssertTrue(plus(in: pane.bar).isHittable, "+ must stay hittable while the bar overflows")
    }

    @MainActor
    func testDraggingAChipReordersTabs() throws {
        let titles = ["Alpha", "Bravo", "Charlie"]
        let app = launch(tabs: titles)
        defer { app.terminate() }
        XCTAssertEqual(order(of: titles, in: app), titles)

        let alpha = BattyUITestHarness.tabChip(named: "Alpha", in: app)
        let charlie = BattyUITestHarness.tabChip(named: "Charlie", in: app)
        alpha.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: charlie.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))

        XCTAssertTrue(
            waitFor({ self.order(of: titles, in: app) == ["Bravo", "Charlie", "Alpha"] }),
            "dragging Alpha onto Charlie gave \(order(of: titles, in: app))"
        )
    }

    @MainActor
    func testDraggingAChipToTheEdgeScrollsTheBar() throws {
        let titles = Self.overflowTitles
        let app = launch(tabs: titles, inSplit: true)
        defer { app.terminate() }
        let pane = try rightmostPane(in: app)
        let bars = BattyScreen.identifiers(withPrefix: "tab-bar.", in: app)
        XCTAssertEqual(bars.count, 2)
        for identifier in bars {
            let holdsChip = BattyScreen.element(identifier, in: app).descendants(matching: .any)
                .matching(identifier: "tab-chip.T01").firstMatch.exists
            XCTAssertEqual(holdsChip, identifier == pane.bar.identifier, "a Tab bar must hold only its own Pane's chips")
        }
        app.typeKey("]", modifierFlags: [.command, .shift])
        XCTAssertTrue(waitFor({ self.isInView("T01", pane, in: app) }), "the first Tab is out of view: \(frames(pane, in: app))")

        let lastVisible = try XCTUnwrap(titles.last { isInView($0, pane, in: app) })
        XCTAssertNotEqual(lastVisible, titles.last, "the Tabs all fit, so nothing here tests scrolling")

        let edge = plus(in: pane.bar).coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: -6, dy: 0))
        BattyUITestHarness.tabChip(named: "T01", in: app)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: edge, withVelocity: .default, thenHoldForDuration: 3)

        XCTAssertTrue(waitFor({
            let order = self.order(of: titles, in: app)
            guard let moved = order.firstIndex(of: "T01"), let edgeTab = order.firstIndex(of: lastVisible) else { return false }
            return moved > edgeTab + 1
        }), "T01 did not land past \(lastVisible), the last Tab visible at the start: \(order(of: titles, in: app))")
    }

    /// The chip's parts are not elements, so they are clicked by offset.
    @MainActor
    func testChipCloseButtonAndContextMenuWork() throws {
        let app = launch(tabs: ["Alpha", "Bravo"])
        defer { app.terminate() }

        let alpha = BattyUITestHarness.tabChip(named: "Alpha", in: app)
        alpha.rightClick()
        let rename = app.menuItems["Rename…"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5), "right-clicking a chip shows no Rename…")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ !rename.exists }), "Escape did not close the chip's menu")

        let bravo = BattyUITestHarness.tabChip(named: "Bravo", in: app)
        bravo.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -17, dy: 0)).click()
        XCTAssertTrue(waitFor({ !bravo.exists }), "the chip's close button did not close its Tab")
        XCTAssertTrue(alpha.exists)
    }
}
