// ProcessStatusPickerTests.swift

import Darwin
import XCTest

/// The Process Status Pane's "Pick a Running Process…" popover: the filter
/// field and follow-by-name (#0486).
///
/// The fixture is a uniquely named copy of `/bin/sleep` (at most 15
/// characters, inside `MAXCOMLEN`, so the name is never truncated) started in
/// a terminal Pane through `batty pane split --command` (a script file, as the other CLI tests do). It cannot be started
/// from the test process: the UI-test runner is sandboxed and exec of a file
/// it wrote is refused (`EPERM`), and a symlink to `/bin/sleep` is listed as
/// `sleep`. Batty is unsandboxed and shares the runner's uid, so the picker
/// lists the fixture. Its pid is read from the picker's row identifier, and
/// it is stopped by closing its Pane.
///
/// `testFirstOpenListsRunningProcesses` pins #0626's first-open behaviour: the
/// picker's first open lists the processes its own action fetched.
nonisolated final class ProcessStatusPickerTests: XCTestCase {
    private var fixtureName: String!
    private var fixturePath: String!
    private var fixtureLogPath: String!
    private var terminalPane: UUID?
    private var scratch: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
        fixtureName = "bt-follow-" + UUID().uuidString.prefix(5).lowercased()
        fixturePath = "/tmp/" + fixtureName
        fixtureLogPath = NSTemporaryDirectory() + "batty-ui-test-fixture-\(UUID().uuidString.prefix(8)).log"
        FileManager.default.createFile(atPath: fixtureLogPath, contents: nil)
    }

    override func tearDownWithError() throws {
        if let log = try? String(contentsOfFile: fixtureLogPath, encoding: .utf8) {
            let attachment = XCTAttachment(string: log)
            attachment.name = "fixture log"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        try? FileManager.default.removeItem(atPath: fixturePath)
        BattyUITestHarness.sweepSentinels()
    }

    // MARK: - Helpers

    @MainActor
    private func launchWithProcessStatusPane() throws -> (app: XCUIApplication, terminal: UUID) {
        let app = BattyUITestHarness.launchBatty()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        app.activate()
        let (_, initial) = try BattyCLI.connect(to: app, from: ProcessStatusPickerTests.self)
        let session = try XCTUnwrap(initial.selectedSession)
        let result = BattyCLI.runExpectingSuccess(["pane", "split", "--view", "process-status", "--pane", session.focusedPaneID.uuidString])
        XCTAssertNotNil(result.ids.last, "pane split --view process-status printed no id")
        XCTAssertTrue(BattyScreen.element("process-status-view", in: app).waitForExistence(timeout: 15))
        terminalPane = session.focusedPaneID
        return (app, session.focusedPaneID)
    }

    /// Splits `terminal` with a Pane that copies `/bin/sleep` to the fixture
    /// path (once) and runs it, so the fixture is a child of the Pane's shell.
    /// Returns once the script has logged its `exec` line.
    @MainActor
    @discardableResult
    private func startFixture(from terminal: UUID) throws -> UUID {
        let token = UUID().uuidString.prefix(6).lowercased()
        let log = fixtureLogPath!, path = fixturePath!
        let body = """
        echo "\(token) $$ $(/bin/date +%s) started" >>\(log)
        if [ -x \(path) ]; then
          echo "\(token) $$ $(/bin/date +%s) reused" >>\(log)
        else
          cp /bin/sleep \(path) 2>>\(log)
          echo "\(token) $$ $(/bin/date +%s) copied rc=$?" >>\(log)
        fi
        echo "\(token) $$ $(/bin/date +%s) exec" >>\(log)
        \(path) 300 2>>\(log)
        echo "\(token) $$ $(/bin/date +%s) rc=$?" >>\(log)
        """
        let command = try BattyCLI.makeScript(in: scratch, named: "fixture-\(UUID().uuidString.prefix(6)).sh", body: body)
        let result = BattyCLI.runExpectingSuccess(["pane", "split", "--pane", terminal.uuidString, "--command", command])
        let pane = try XCTUnwrap(result.ids.last, "pane split --command printed no id")
        guard waitFor({
            guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return false }
            return text.split(separator: "\n").contains { $0.hasPrefix("\(token) ") && $0.hasSuffix(" exec") }
        }, timeout: 60) else {
            XCTFail("the fixture script never reached exec; log=\(String(describing: try? String(contentsOfFile: log, encoding: .utf8)))")
            throw XCTestError(.failureWhileWaiting)
        }
        return pane
    }

    @MainActor
    private func stopFixture(_ pane: UUID) {
        BattyCLI.closeFixturePane(pane)
    }

    @MainActor
    private func openPicker(_ app: XCUIApplication) {
        let choose = BattyScreen.element("process-status.choose-process", in: app)
        XCTAssertTrue(choose.waitForExistence(timeout: 10), "no Choose Process… menu")
        XCTAssertTrue(waitFor({ choose.isHittable }, timeout: 10), "the Choose Process… menu is not hittable")
        choose.click()
        let item = app.menuItems["Pick a Running Process…"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Pick a Running Process… item")
        item.click()
        let opened = BattyScreen.element("process-status.picker.filter-field", in: app).waitForExistence(timeout: 10)
        XCTAssertTrue(opened, "the picker did not open; popovers=\(app.popovers.count)")
    }

    /// Resolving every row of an unfiltered list element by element takes
    /// minutes under XCUITest (hundreds of rows), so rows are counted and
    /// addressed through the query instead of enumerated.
    @MainActor
    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "process-status.picker.row."))
    }

    @MainActor
    private func value(_ identifier: String, in app: XCUIApplication) -> String? {
        BattyScreen.element(identifier, in: app).value as? String
    }

    @MainActor
    private func pid(ofRow identifier: String) -> pid_t? {
        pid_t(identifier.dropFirst("process-status.picker.row.".count))
    }

    /// Opens the picker once, filtered to the fixture's name, and returns its
    /// pid. Callers start the fixture first and wait for its `exec` line, so
    /// the list fetched by this open already holds it; there is deliberately
    /// no reopen, which would hide a picker that opens on a stale or empty
    /// list. Leaves the picker open with the name typed.
    @MainActor
    private func openPickerOnFixture(_ app: XCUIApplication, excluding stale: pid_t? = nil) throws -> pid_t {
        try openPickerOnFixtures(app, count: 1, excluding: stale)[0]
    }

    /// As ``openPickerOnFixture(_:excluding:)`` for `count` same-named
    /// fixtures; the pids come back in row order.
    @MainActor
    private func openPickerOnFixtures(_ app: XCUIApplication, count: Int, excluding stale: pid_t? = nil) throws -> [pid_t] {
        openPicker(app)
        app.typeText(fixtureName)
        var found: [pid_t] = []
        waitFor({
            let rows = self.rows(app)
            guard rows.count == count else { return false }
            let pids = (0..<count).compactMap { self.pid(ofRow: rows.element(boundBy: $0).identifier) }
            guard pids.count == count, !pids.contains(where: { $0 == stale }) else { return false }
            found = pids
            return true
        }, timeout: 5)
        if !found.isEmpty { return found }
        let dump = failureDump(app)
        XCTFail("the fixture \(fixtureName!) never appeared in the picker; \(dump)")
        throw XCTestError(.failureWhileWaiting)
    }

    /// Collects what distinguishes the candidate causes when the fixture row
    /// is missing: the filter value, the unfiltered row count (0 means the
    /// process walk failed), the fixture log, and a `ps`/unified-log snapshot
    /// taken from a Batty Pane. Never asserts.
    @MainActor
    private func failureDump(_ app: XCUIApplication) -> String {
        let filter = value("process-status.picker.filter-field", in: app) ?? "<nil>"
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        waitFor({ self.rows(app).count > 0 }, timeout: 5)
        let unfiltered = rows(app).count
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        waitFor({ !app.popovers.firstMatch.exists }, timeout: 5)
        let log = (try? String(contentsOfFile: fixtureLogPath, encoding: .utf8)) ?? "<no log>"
        let exists = FileManager.default.fileExists(atPath: fixturePath)
        var snapshot = "<no snapshot>"
        if let terminal = terminalPane {
            let diag = BattyUITestHarness.sentinelPath(named: "diag") + ".txt"
            let done = diag + ".done"
            let predicate = #"process IN {"amfid","syspolicyd","XprotectService","kernel"} AND (eventMessage CONTAINS "bt-" OR eventMessage CONTAINS "sleep")"#
            let body = """
            { /bin/ps -axo pid,ppid,stat,etime,comm; /usr/bin/log show --last 3m --style compact --predicate '\(predicate)'; } >\(diag) 2>&1
            echo done >\(done)
            """
            if let command = try? BattyCLI.makeScript(in: scratch, named: "diag-\(UUID().uuidString.prefix(6)).sh", body: body) {
                let pane = BattyCLI.run(["pane", "split", "--pane", terminal.uuidString, "--command", command]).ids.last
                if BattyUITestHarness.waitForFile(at: done, timeout: 90), let text = try? String(contentsOfFile: diag, encoding: .utf8) {
                    let attachment = XCTAttachment(string: text)
                    attachment.name = "process snapshot"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    let relevant = text.split(separator: "\n").filter { $0.contains("bt-") || $0.contains(" sh") || $0.contains("cp") }
                    snapshot = relevant.prefix(40).joined(separator: "\n")
                }
                if let pane { _ = BattyCLI.run(["pane", "close", "--pane", pane.uuidString, "--force"]) }
            }
        }
        return "filter=\(filter) unfiltered=\(unfiltered) fixtureExists=\(exists) log=\(log) snapshot=\n\(snapshot)"
    }

    // MARK: - Tests

    @MainActor
    func testFirstOpenListsRunningProcesses() throws {
        let (app, _) = try launchWithProcessStatusPane()
        defer { app.terminate() }

        openPicker(app)
        XCTAssertTrue(
            waitFor({ self.rows(app).count > 0 }, timeout: 10),
            "the first open of Pick a Running Process… listed no processes; the popover was built from a stale list (#0626)"
        )
        XCTAssertFalse(
            BattyScreen.element("process-status.picker.empty", in: app).exists,
            "the first open of Pick a Running Process… showed the empty state; the popover was built from a stale list (#0626)"
        )
    }

    @MainActor
    func testFilterByNameNarrowsToTheFixtureAndReturnPinsIt() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))
        XCTAssertEqual(value("process-status.mode", in: app), "pinned")
    }

    @MainActor
    func testPinnedProcessShowsItsFolderRow() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))
        XCTAssertTrue(waitFor({ BattyScreen.element("process-status.folder", in: app).exists }, timeout: 15),
                      "a pinned process the user owns shows its working folder")
    }

    @MainActor
    func testFilterByPidListsItFirstAndEscapeClearsThenDismisses() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        let expected = "process-status.picker.row.\(pid)"
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.rows(app).count > 1 }, timeout: 10), "Escape should clear the query and bring the rows back")
        let unfiltered = rows(app).count

        app.typeText(String(pid))
        XCTAssertTrue(waitFor({ BattyScreen.element(expected, in: app).exists }, timeout: 10))
        XCTAssertEqual(rows(app).element(boundBy: 0).identifier, expected, "an exact pid match is listed first")
        XCTAssertLessThanOrEqual(rows(app).count, unfiltered)

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.rows(app).count > 1 }, timeout: 10), "Escape should clear the query and bring the rows back")
        XCTAssertTrue(app.popovers.firstMatch.exists)

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !app.popovers.firstMatch.exists }, timeout: 10), "a second Escape should dismiss the popover")

        openPicker(app)
        app.typeText(String(pid))
        XCTAssertTrue(waitFor({ BattyScreen.element(expected, in: app).exists }, timeout: 10))
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15), "Down then Return should pick the highlighted exact-pid row")
    }

    @MainActor
    func testNoMatchShowsTheEmptyState() throws {
        let (app, _) = try launchWithProcessStatusPane()
        defer { app.terminate() }

        openPicker(app)
        app.typeText("zz-no-such-process-\(UUID().uuidString.prefix(8))")
        XCTAssertTrue(BattyScreen.element("process-status.picker.empty", in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(rows(app).count, 0)
    }

    @MainActor
    func testFollowByNameReconnectsToEachReplacement() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        var fixturePane = try startFixture(from: terminal)

        var current = try openPickerOnFixture(app)
        let toggle = BattyScreen.element("process-status.picker.follow-by-name", in: app)
        XCTAssertTrue(toggle.exists)
        toggle.click()
        BattyScreen.element("process-status.picker.row.\(current)", in: app).click()

        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(current) }, timeout: 15))
        XCTAssertEqual(value("process-status.mode", in: app), "following-name")

        for round in 1...2 {
            stopFixture(fixturePane)
            XCTAssertTrue(
                waitFor({ self.value("process-status.state-chip", in: app) == "waiting" }, timeout: 20),
                "round \(round): chip was \(String(describing: value("process-status.state-chip", in: app)))"
            )
            XCTAssertTrue(BattyScreen.element("process-status.waiting-banner", in: app).waitForExistence(timeout: 10))

            fixturePane = try startFixture(from: terminal)
            XCTAssertTrue(
                waitFor({
                    guard let shown = self.value("process-status.pid", in: app), let pid = pid_t(shown) else { return false }
                    return pid != current
                }, timeout: 20),
                "round \(round): pid stayed \(String(describing: value("process-status.pid", in: app)))"
            )
            XCTAssertTrue(waitFor({ self.value("process-status.state-chip", in: app) == "running" }, timeout: 15))
            XCTAssertEqual(value("process-status.mode", in: app), "following-name")
            XCTAssertFalse(BattyScreen.element("process-status.waiting-banner", in: app).exists)
            current = try XCTUnwrap(self.value("process-status.pid", in: app).flatMap { pid_t($0) })
        }
    }

    @MainActor
    func testFollowByNameIsOfferedAfterExitAndPicksUpTheRelaunch() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        let first = try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))
        XCTAssertEqual(value("process-status.mode", in: app), "pinned")

        stopFixture(first)
        XCTAssertTrue(BattyScreen.element("process-status.exited-banner", in: app).waitForExistence(timeout: 20))

        let choose = BattyScreen.element("process-status.choose-process", in: app)
        choose.click()
        let item = app.menuItems["Follow \u{201C}\(fixtureName!)\u{201D} by Name"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Follow by Name item after the process exited")
        item.click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "following-name" }, timeout: 10))

        try startFixture(from: terminal)
        XCTAssertTrue(
            waitFor({
                guard let shown = self.value("process-status.pid", in: app), let now = pid_t(shown) else { return false }
                return now != pid
            }, timeout: 20),
            "pid stayed \(String(describing: value("process-status.pid", in: app)))"
        )
        XCTAssertTrue(waitFor({ self.value("process-status.state-chip", in: app) == "running" }, timeout: 15))
    }

    @MainActor
    func testFollowByNameFromTheSecondRowFollowsThatProcess() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        try startFixture(from: terminal)
        try startFixture(from: terminal)

        let pids = try openPickerOnFixtures(app, count: 2)
        let toggle = BattyScreen.element("process-status.picker.follow-by-name", in: app)
        XCTAssertTrue(toggle.exists)
        toggle.click()
        BattyScreen.element("process-status.picker.row.\(pids[1])", in: app).click()

        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pids[1]) }, timeout: 15))
        XCTAssertEqual(value("process-status.mode", in: app), "following-name")
    }

    @MainActor
    func testExitedBannerFollowButtonThenRelaunch() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        let first = try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))

        stopFixture(first)
        XCTAssertTrue(BattyScreen.element("process-status.exited-banner", in: app).waitForExistence(timeout: 20))
        let follow = BattyScreen.element("process-status.follow-by-name", in: app)
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "no follow button in the Exited banner")
        follow.click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "following-name" }, timeout: 10))

        try startFixture(from: terminal)
        XCTAssertTrue(
            waitFor({
                guard let shown = self.value("process-status.pid", in: app), let now = pid_t(shown) else { return false }
                return now != pid
            }, timeout: 20),
            "pid stayed \(String(describing: value("process-status.pid", in: app)))"
        )
        XCTAssertTrue(waitFor({ self.value("process-status.state-chip", in: app) == "running" }, timeout: 15))
    }

    @MainActor
    func testHeaderFollowAndStopButtonsWhileRunning() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        try startFixture(from: terminal)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))

        let follow = BattyScreen.element("process-status.follow-by-name", in: app)
        XCTAssertTrue(follow.waitForExistence(timeout: 5), "no follow button in the header")
        XCTAssertFalse(BattyScreen.element("process-status.stop-following", in: app).exists)
        follow.click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "following-name" }, timeout: 10))
        XCTAssertEqual(value("process-status.pid", in: app), String(pid))

        let stop = BattyScreen.element("process-status.stop-following", in: app)
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "no stop button while following by name")
        XCTAssertFalse(BattyScreen.element("process-status.follow-by-name", in: app).exists)
        stop.click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "pinned" }, timeout: 10))
        XCTAssertEqual(value("process-status.pid", in: app), String(pid))
    }

    @MainActor
    func testEmptyStateButtonsOpenThePickerAndFollowAPane() throws {
        let (app, terminal) = try launchWithProcessStatusPane()
        defer { app.terminate() }
        let fixturePane = try startFixture(from: terminal)

        _ = try openPickerOnFixture(app)
        BattyScreen.element("process-status.picker.follow-by-name", in: app).click()
        let rowQuery = rows(app)
        XCTAssertTrue(waitFor({ rowQuery.count == 1 }, timeout: 10))
        rowQuery.element(boundBy: 0).click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "following-name" }, timeout: 15))

        stopFixture(fixturePane)
        XCTAssertTrue(waitFor({ self.value("process-status.state-chip", in: app) == "waiting" }, timeout: 20))
        BattyScreen.element("process-status.stop-following", in: app).click()
        XCTAssertTrue(BattyScreen.element("process-status.no-selection", in: app).waitForExistence(timeout: 10))

        BattyScreen.element("process-status.empty.pick-process", in: app).click()
        XCTAssertTrue(BattyScreen.element("process-status.picker.filter-field", in: app).waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !app.popovers.firstMatch.exists }, timeout: 10))

        let pane = BattyScreen.element("process-status.empty.follow-pane", in: app)
        XCTAssertTrue(pane.waitForExistence(timeout: 5))
        pane.click()
        let item = pane.menuItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no terminal Pane in the empty state's menu")
        item.click()
        XCTAssertTrue(waitFor({ self.value("process-status.mode", in: app) == "following-tab" }, timeout: 10))
        XCTAssertFalse(BattyScreen.element("process-status.no-selection", in: app).exists)
    }
}
