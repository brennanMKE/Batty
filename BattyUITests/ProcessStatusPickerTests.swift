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
    private var statusPane: UUID?
    private var scratch: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
        nameFixture()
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

    private func nameFixture() {
        fixtureName = "bt-follow-" + UUID().uuidString.prefix(5).lowercased()
        fixturePath = "/tmp/" + fixtureName
    }

    @MainActor
    private func launchWithProcessStatusPane() throws -> (app: XCUIApplication, terminal: UUID) {
        let (app, terminal) = try launchConnected()
        try openNewProcessStatusPane(in: app)
        return (app, terminal)
    }

    @MainActor
    private func launchConnected() throws -> (app: XCUIApplication, terminal: UUID) {
        let app = BattyUITestHarness.launchBatty()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        app.activate()
        let (_, initial) = try BattyCLI.connect(to: app, from: ProcessStatusPickerTests.self)
        let session = try XCTUnwrap(initial.selectedSession)
        terminalPane = session.focusedPaneID
        statusPane = nil
        return (app, session.focusedPaneID)
    }

    /// Opens a Process Status Pane beside the terminal, and closes the one an
    /// earlier step used with the process it was pinned to.
    @MainActor
    private func openNewProcessStatusPane(in app: XCUIApplication) throws {
        let view = BattyScreen.element("process-status-view", in: app)
        if let old = statusPane {
            BattyCLI.runExpectingSuccess(["pane", "close", "--pane", old.uuidString])
            XCTAssertTrue(waitFor({ !view.exists }, timeout: 10), "the last step's Process Status Pane stayed")
        }
        let terminal = try XCTUnwrap(terminalPane)
        let result = BattyCLI.runExpectingSuccess(["pane", "split", "--view", "process-status", "--pane", terminal.uuidString])
        XCTAssertNotNil(result.ids.last, "pane split --view process-status printed no id")
        statusPane = result.ids.last
        XCTAssertTrue(view.waitForExistence(timeout: 15))
    }

    /// Splits `terminal` with a Pane that copies `/bin/sleep` to the fixture
    /// path (once) and runs it, so the fixture is a child of the Pane's shell.
    /// Returns once the script has logged its `exec` line. `below` leaves
    /// `terminal` its width, for a status Pane that is split off afterwards.
    @MainActor
    @discardableResult
    private func startFixture(from terminal: UUID, below: Bool = false) throws -> UUID {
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
        \(path) 900 2>>\(log)
        echo "\(token) $$ $(/bin/date +%s) rc=$?" >>\(log)
        """
        let command = try BattyCLI.makeScript(in: scratch, named: "fixture-\(UUID().uuidString.prefix(6)).sh", body: body)
        let result = BattyCLI.runExpectingSuccess(["pane", "split", below ? "--vertical" : "--horizontal", "--pane", terminal.uuidString, "--command", command])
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
    private func openPickerOnFixture(_ app: XCUIApplication) throws -> pid_t {
        openPicker(app)
        app.typeText(fixtureName)
        var found: pid_t?
        waitFor({
            let rows = self.rows(app)
            guard rows.count == 1 else { return false }
            found = self.pid(ofRow: rows.element(boundBy: 0).identifier)
            return found != nil
        }, timeout: 5)
        if let found { return found }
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

        // A click picks its own row, not the first one.
        let second = rows(app).element(boundBy: 1)
        let picked = try XCTUnwrap(pid(ofRow: second.identifier))
        second.click()
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(picked) }, timeout: 15),
                      "a click on the row of \(picked) shows \(String(describing: value("process-status.pid", in: app)))")
        XCTAssertEqual(value("process-status.mode", in: app), "pinned")
    }

    @MainActor
    private func filterByNameNarrowsToTheFixtureAndReturnPinsIt(_ app: XCUIApplication) throws {
        try openNewProcessStatusPane(in: app)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))
        XCTAssertEqual(value("process-status.mode", in: app), "pinned")
    }

    @MainActor
    private func pinnedProcessShowsItsFolderRow(_ app: XCUIApplication) throws {
        try openNewProcessStatusPane(in: app)

        let pid = try openPickerOnFixture(app)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ self.value("process-status.pid", in: app) == String(pid) }, timeout: 15))
        XCTAssertTrue(waitFor({ BattyScreen.element("process-status.folder", in: app).exists }, timeout: 15),
                      "a pinned process the user owns shows its working folder")
    }

    @MainActor
    private func filterByPidListsItFirstAndEscapeClearsThenDismisses(_ app: XCUIApplication) throws {
        try openNewProcessStatusPane(in: app)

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

    /// One fixture for all: closing its Pane or the app ends it, so a new launch
    /// starts another one under a new name.
    @MainActor
    func testFilteringAndPinningAProcess() throws {
        let shared = SharedLaunch(self) {
            self.nameFixture()
            let (app, terminal) = try self.launchConnected()
            try self.startFixture(from: terminal, below: true)
            return app
        }
        defer { shared.end() }
        shared.step("NoMatchShowsTheEmptyState", noMatchShowsTheEmptyState)
        shared.step("FilterByPidListsItFirstAndEscapeClearsThenDismisses", filterByPidListsItFirstAndEscapeClearsThenDismisses)
        shared.step("FilterByNameNarrowsToTheFixtureAndReturnPinsIt", filterByNameNarrowsToTheFixtureAndReturnPinsIt)
        shared.step("PinnedProcessShowsItsFolderRow", pinnedProcessShowsItsFolderRow)
    }

    @MainActor
    private func noMatchShowsTheEmptyState(_ app: XCUIApplication) throws {
        try openNewProcessStatusPane(in: app)

        openPicker(app)
        app.typeText("zz-no-such-process-\(UUID().uuidString.prefix(8))")
        XCTAssertTrue(BattyScreen.element("process-status.picker.empty", in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(rows(app).count, 0)
        for _ in 0..<2 { app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: []) }
        XCTAssertTrue(waitFor({ !app.popovers.firstMatch.exists }, timeout: 10), "Escape twice did not close the picker")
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

        // Stopped while nothing runs, the Pane is empty; both of its own buttons lead on.
        stopFixture(fixturePane)
        XCTAssertTrue(waitFor({ self.value("process-status.state-chip", in: app) == "waiting" }, timeout: 20))
        BattyScreen.element("process-status.stop-following", in: app).click()
        XCTAssertTrue(BattyScreen.element("process-status.no-selection", in: app).waitForExistence(timeout: 10))

        BattyScreen.element("process-status.empty.pick-process", in: app).click()
        XCTAssertTrue(BattyScreen.element("process-status.picker.filter-field", in: app).waitForExistence(timeout: 10), "the empty Pane's button opened no picker")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !app.popovers.firstMatch.exists }, timeout: 10), "Escape did not close the picker")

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
