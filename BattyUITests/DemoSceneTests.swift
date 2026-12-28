// DemoSceneTests.swift

import XCTest

/// The three featured website demo clips (#0505, #0802), one scene per test. Each scene drives
/// the real app inside the Tart VM while XCTest records the screen, and writes
/// a cue sheet (`demo.<clip>.cues.json`, attached with `.keepAlways`) so the
/// host-side edit (`tools/demo/DemoCut`) trims, speeds up and overlays by
/// cue, not by hard-coded timestamps.
///
/// On request only: it skips unless `tools/run-ui-tests-vm.sh` ran in demo
/// mode (`BATTY_UI_DEMO=1`) with a filter naming this class, which exports
/// `BATTY_UI_DEMO=1` to the runner. It also skips outside the Tart VM. The
/// repositories, Node and the agent stand-in it uses come from
/// `tools/demo/guest-setup.sh`.
///
/// Pacing lives here (short holds so a viewer can read the result of a step);
/// dead time is cut in the edit. Long waits are bracketed with
/// `speedStart` / `speedEnd` cues and are recorded at real speed.
nonisolated final class DemoSceneTests: ProjectsUITestCase {
    private var origin = Date()
    private var clip = "scene"
    private var cues: [[String: Any]] = []
    private var notes: [String] = []
    private var preexec = ""

    /// The guest starts in Light. Every scene runs Dark, so the Sidebar, chrome and view
    /// Panes match the dark terminal Themes. Set once per run, through System Settings
    /// (`defaults write -g AppleInterfaceStyle` does not darken the app in the guest).
    nonisolated(unsafe) private static var guestIsDark = false

    private static var isVirtualMachine: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }

    private static let home: String = {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { return String(cString: dir) }
        return "/Users/admin"
    }()

    override func setUpWithError() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["BATTY_UI_DEMO"] == "1",
            "DemoSceneTests runs on request only: BATTY_UI_DEMO=1 tools/run-ui-tests-vm.sh BattyUITests/DemoSceneTests"
        )
        try XCTSkipUnless(Self.isVirtualMachine, "DemoSceneTests drives a whole desktop; run it in the Tart VM only")
        try super.setUpWithError()
        origin = Date()
        cues = []
        notes = []
        if !Self.guestIsDark {
            let scratch = try XCTUnwrap(scratch)
            try MainActor.assumeIsolated { try Self.makeGuestDark(scratch: scratch) }
            Self.guestIsDark = true
        }
    }

    @MainActor
    private static func makeGuestDark(scratch: URL) throws {
        let app = BattyUITestHarness.launchBatty()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        let (_, initial) = try BattyCLI.connect(to: app, from: DemoSceneTests.self)
        let session = try XCTUnwrap(initial.selectedSession)
        let command = try BattyCLI.makeScript(
            in: scratch,
            named: "open-appearance-settings.sh",
            body: "open 'x-apple.systempreferences:com.apple.Appearance-Settings.extension'"
        )
        let scriptPane = try XCTUnwrap(BattyCLI.runExpectingSuccess(["pane", "split", "--pane", session.focusedPaneID.uuidString, "--command", command]).ids.last)
        let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(settings.windows.firstMatch.waitForExistence(timeout: 30), "System Settings did not open")
        let choice = settings.descendants(matching: .any).matching(NSPredicate(format: "label == 'Dark' OR title == 'Dark'")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 15), "no Dark control in System Settings > Appearance")
        choice.click()
        BattyCLI.closeFixturePane(scriptPane)
        BattyUITestHarness.pause(2)
        settings.terminate()
    }

    override func tearDownWithError() throws {
        if !cues.isEmpty {
            let sheet: [String: Any] = ["clip": clip, "duration": now, "cues": cues, "notes": notes]
            if let data = try? JSONSerialization.data(withJSONObject: sheet, options: [.prettyPrinted, .sortedKeys]) {
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
                attachment.name = "demo.\(clip).cues.json"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        try super.tearDownWithError()
    }

    // MARK: - Cues and pacing

    private var now: Double { Date().timeIntervalSince(origin) }

    /// `kind` is one of `start`, `end`, `poster`, `callout`, `speedStart`, `speedEnd`.
    private func mark(_ id: String, _ kind: String = "callout") {
        cues.append(["t": now, "kind": kind, "id": id])
    }

    private func note(_ text: String) {
        notes.append("\(String(format: "%.1f", now))s \(text)")
    }

    /// Zoom the edit in on `frame` (screen points, so the same as recording pixels) until `zoomOut`.
    /// The rect is widened to 16:9, at least `width` wide, and kept on screen.
    private func zoomIn(_ id: String, around frame: CGRect, width: CGFloat = 760) {
        let w = max(width, frame.width * 1.15)
        let h = w * 9 / 16
        let x = min(max(0, frame.midX - w / 2), 1920 - w)
        let y = min(max(0, frame.midY - h / 2), 1080 - h)
        cues.append(["t": now, "kind": "zoomStart", "id": id, "rect": [x, y, w, h]])
    }

    private func zoomOut(_ id: String) {
        cues.append(["t": now, "kind": "zoomEnd", "id": id])
    }

    private func beat(_ seconds: Double = 0.8) {
        BattyUITestHarness.pause(seconds)
    }

    private func repo(_ slug: String) -> URL {
        URL(filePath: Self.home).appending(path: "Developer/\(slug)")
    }

    // MARK: - Scene plumbing

    /// Launches Batty with `projects` and `script`, fills the display, clears
    /// the guest's banners and connects the CLI. Everything before the
    /// scene's `start` cue is trimmed away.
    @MainActor
    private func launchScene(_ name: String, projects: [[String: Any]]? = nil, theme: String? = "Adventure Time", environment: [String: String] = [:], extraArguments: [String] = [], minimumWidth: CGFloat = 1500) throws -> XCUIApplication {
        clip = name
        preexec = BattyUITestHarness.sentinelPath(named: "preexec")
        var script: [[String: Any]] = []
        if let theme { script.append(["intent": "applyTheme", "name": theme]) }
        let (app, _) = try launchApp(projects: projects ?? [], script: script, extraArguments: extraArguments, extraEnvironment: environment.merging(["DEMO_PREEXEC_FILE": preexec]) { current, _ in current })
        dismissBanners(in: app)
        zoomWindow(in: app, minimumWidth: minimumWidth)
        return app
    }

    @MainActor
    private func zoomWindow(in app: XCUIApplication, minimumWidth: CGFloat) {
        let window = app.menuBars.firstMatch.menuBarItems["Window"]
        guard window.waitForExistence(timeout: 5) else { return note("no Window menu") }
        window.click()
        let zoom = window.menus.firstMatch.menuItems["Zoom"]
        if zoom.waitForExistence(timeout: 3) { zoom.click() } else { closeMenus(app) }
        _ = waitFor({ app.windows.firstMatch.frame.width > minimumWidth }, timeout: 5)
        note("window \(Int(app.windows.firstMatch.frame.width))x\(Int(app.windows.firstMatch.frame.height))")
    }

    /// A Session in the clone, once the Sidebar has named it from its folder or branch.
    private func newSession(_ slug: String) throws -> (session: CLITopology.Session, paneID: UUID) {
        let created = try BattyCLI.newSession(at: repo(slug))
        let named = BattyCLI.waitForTopology(timeout: 15) { topology in
            guard let name = topology.session(created.session.id)?.name else { return false }
            return name.range(of: #"^Session \d+$"#, options: .regularExpression) == nil
        }
        if let session = named?.session(created.session.id) { return (session, created.paneID) }
        note("Session \(created.session.name) kept its default name")
        return created
    }

    /// Types `text` and Return into whatever has keyboard focus, then waits for the shell's
    /// preexec hook to report the line was submitted (typing into a terminal lags the call).
    @MainActor
    private func submit(_ text: String, in app: XCUIApplication) {
        try? FileManager.default.removeItem(atPath: preexec)
        app.typeText(text)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        if !waitFor({ FileManager.default.fileExists(atPath: self.preexec) }, timeout: 20) {
            note("no preexec signal for: \(text)")
        }
    }

    /// Types `command` into the Pane's terminal and presses Return.
    @MainActor
    private func run(_ command: String, pane: UUID, app: XCUIApplication) {
        let terminal = BattyScreen.terminalPane(pane, in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "no terminal for Pane \(pane)")
        terminal.click()
        submit(command, in: app)
    }

    /// Opens a Git Status group (they start collapsed) by clicking its disclosure arrow, at the
    /// leading edge of the group's row, then waits for `row` to appear.
    @MainActor
    private func expandGitGroup(_ prefix: String, until row: String, in app: XCUIApplication) {
        let header = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 15), "Git Status never listed \(prefix)")
        for dx in [CGFloat(10), 22, 36] {
            if element(row, in: app).exists { return }
            header.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: dx, dy: header.frame.height / 2)).click()
            if element(row, in: app).waitForExistence(timeout: 3) { return }
        }
    }

    @MainActor
    private func chord(_ character: String, _ flags: XCUIElement.KeyModifierFlags, in app: XCUIApplication) {
        app.typeKey(character, modifierFlags: flags)
    }

    @MainActor
    private func key(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags = [], in app: XCUIApplication) {
        app.typeKey(key.rawValue, modifierFlags: flags)
    }

    @MainActor
    private func terminalPanes(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'"))
    }

    /// A real Project record for a clone under `~/Developer`.
    private func project(_ name: String, slug: String, layout: [String: Any], startup: Bool = false, symbol: String? = nil, color: Int = 0) -> [String: Any] {
        ProjectFixture.project(name: name, root: repo(slug), layout: layout, runStartupCommands: startup, symbol: symbol, color: color)
    }

    // MARK: - Featured-clip helpers

    /// The Background Sets image clip 02 gives its Project: "Harbor Lights" from the
    /// "Future Cities" set of the built-in catalog. Dark and low-detail, so terminal text
    /// stays readable over it.
    private static let backgroundStem = "06-harbor-lights"

    /// The `acme-web` Session every featured clip works in, named "acme-web", with the
    /// launch Session closed so the Sidebar holds only the story's Sessions.
    @MainActor
    private func acmeSession(in app: XCUIApplication) throws -> (session: CLITopology.Session, paneID: UUID) {
        let launch = BattyCLI.topology()?.sessions.map(\.id) ?? []
        let created = try newSession("acme-web")
        BattyCLI.runExpectingSuccess(["session", "rename", "acme-web", "--session", created.session.id.uuidString])
        for id in launch where id != created.session.id {
            BattyCLI.runExpectingSuccess(["session", "close", "--session", id.uuidString])
        }
        XCTAssertNotNil(BattyCLI.waitForTopology { topology in
            topology.session(created.session.id)?.name == "acme-web" && launch.allSatisfy { topology.session($0) == nil }
        }, "the acme-web Session was not set up")
        return created
    }

    /// Whether something accepts connections on 127.0.0.1:`port`.
    private func isListening(_ port: Int) -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/nc")
        process.arguments = ["-z", "-G", "1", "127.0.0.1", String(port)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Off camera: ends a dev server an earlier scene may have left behind.
    @MainActor
    private func freePort5173(pane: UUID, app: XCUIApplication) {
        guard isListening(5173) else { return }
        run("pkill -f 'node server.js'; clear", pane: pane, app: app)
        if !waitFor({ !self.isListening(5173) }, timeout: 15) { note("port 5173 still busy") }
    }

    /// The focused Pane after a split, which is the new one.
    private func focusedPane(after previous: Set<UUID>, in session: UUID) -> UUID? {
        let topology = BattyCLI.waitForTopology { topology in
            guard let s = topology.session(session) else { return false }
            return !previous.contains(s.focusedPaneID) && s.pane(s.focusedPaneID)?.kind == "terminal"
        }
        return topology?.session(session)?.focusedPaneID
    }

    private func paneIDs(in session: UUID) -> Set<UUID> {
        Set(BattyCLI.topology()?.session(session)?.panes.map(\.id) ?? [])
    }

    /// ⌘D then ⌘⇧D from the dev-server Pane, then the tests in watch mode in the bottom
    /// Pane. Returns the right (B) and bottom (C) Panes.
    @MainActor
    private func splitAndStack(session: UUID, in app: XCUIApplication, cue: (String) -> Void) throws -> (b: UUID, c: UUID) {
        cue("split")
        var known = paneIDs(in: session)
        chord("d", .command, in: app)
        let b = try XCTUnwrap(focusedPane(after: known, in: session), "⌘D did not add a Pane")
        beat(1.0)
        cue("stack")
        known = paneIDs(in: session)
        chord("d", [.command, .shift], in: app)
        let c = try XCTUnwrap(focusedPane(after: known, in: session), "⌘⇧D did not add a Pane")
        beat(0.4)
        mark("typing", "speedStart")
        submit("npm test -- --watch", in: app)
        mark("typing", "speedEnd")
        beat(1.2)
        return (b, c)
    }

    // Setup (Sessions, servers, shells) happens before the `start` cue. Each clip runs
    // 20-30 s after the cut. Waits for the app or a command are bracketed with
    // `speedStart` / `speedEnd` so the edit plays them fast; beats are real time.

    // MARK: - 01 Splits and status views

    @MainActor
    func testClip01SplitsAndStatusViews() throws {
        let ready = BattyUITestHarness.sentinelPath(named: "dev-ready")
        let app = try launchScene("01-splits", environment: ["DEMO_READY_FILE": ready])
        defer { app.terminate() }

        let acme = try acmeSession(in: app)
        let sessionID = acme.session.id
        let a = acme.paneID
        freePort5173(pane: a, app: app)
        run("clear; npm run dev", pane: a, app: app)
        XCTAssertTrue(waitFor({ FileManager.default.fileExists(atPath: ready) }, timeout: 60), "npm run dev never listened (node missing?)")
        beat(1.0)

        mark("start", "start")
        beat(1.0)
        let (b, _) = try splitAndStack(session: sessionID, in: app) { mark($0) }

        mark("git")
        chord("g", .command, in: app)
        mark("git", "speedStart")
        XCTAssertTrue(element("git-status.snapshot", in: app).waitForExistence(timeout: 20), "the Git Status Pane did not appear")
        mark("git", "speedEnd")
        expandGitGroup("Changes", until: "git-status.file.src/app.ts", in: app)
        beat(0.8)
        mark("typing2", "speedStart")
        run("git add src/app.ts", pane: b, app: app)
        mark("typing2", "speedEnd")
        let staged = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Staged'")).firstMatch
        XCTAssertTrue(staged.waitForExistence(timeout: 15), "src/app.ts never moved to Staged")
        expandGitGroup("Staged", until: "git-status.file.src/app.ts", in: app)
        beat(1.5)

        mark("metrics")
        chord("e", .command, in: app)
        XCTAssertTrue(waitFor({ BattyCLI.topology()?.session(sessionID)?.panes.contains { $0.kind.lowercased().contains("metric") } == true }, timeout: 15), "no System Metrics Pane")
        beat(2.0)

        mark("process")
        BattyScreen.terminalPane(a, in: app).click()
        chord("j", .command, in: app)
        XCTAssertTrue(element("process-status-view", in: app).waitForExistence(timeout: 15), "the Process Status Pane did not appear")
        note("panes \(BattyCLI.topology()?.session(sessionID)?.panes.map(\.kind) ?? [])")
        beat(2.0)

        mark("resize")
        BattyScreen.terminalPane(b, in: app).click()
        key(.rightArrow, [.command, .control], in: app)
        beat(0.5)
        key(.downArrow, [.command, .control], in: app)
        beat(0.5)
        chord("t", .command, in: app)
        beat(1.2)

        mark("hold")
        mark("poster", "poster")
        beat(3.0)
        mark("end", "end")
    }

    // MARK: - 02 Projects

    @MainActor
    func testClip02Projects() throws {
        let ready = BattyUITestHarness.sentinelPath(named: "dev-ready")
        let notes = project("Notes", slug: "demo/notes", layout: ProjectFixture.terminal(), symbol: "document", color: 7)
        let app = try launchScene("02-projects", projects: [notes], environment: ["DEMO_READY_FILE": ready])
        defer { app.terminate() }

        let acme = try acmeSession(in: app)
        let sessionID = acme.session.id
        // Off camera: acme-web (closing the launch Session), then Notes, then the clip 01
        // workspace in acme-web. Notes stays open so closing acme-web leaves a Session.
        let opened = BattyCLI.runExpectingSuccess(["project", "open", "Notes", "--json"])
        let notesID = try XCTUnwrap((CLITopology.jsonObject(in: opened.output)?["sessionID"] as? String).flatMap(UUID.init(uuidString:)), "no sessionID for Notes")
        let notesSession = try XCTUnwrap(BattyCLI.waitForTopology { $0.session(notesID) != nil }?.session(notesID), "Notes never opened")
        run("git log --oneline -3", pane: notesSession.focusedPaneID, app: app)

        BattyUITestHarness.sessionRow(named: "acme-web", in: app).click()
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == sessionID })
        freePort5173(pane: acme.paneID, app: app)
        run("clear; npm run dev", pane: acme.paneID, app: app)
        XCTAssertTrue(waitFor({ FileManager.default.fileExists(atPath: ready) }, timeout: 60), "npm run dev never listened (node missing?)")
        _ = try splitAndStack(session: sessionID, in: app) { _ in }
        chord("g", .command, in: app)
        XCTAssertTrue(element("git-status.snapshot", in: app).waitForExistence(timeout: 20), "the Git Status Pane did not appear")
        chord("e", .command, in: app)
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.session(sessionID)?.visiblePanes.count == 5 }, "the workspace does not have five Panes")
        beat(2.0)
        cues = []

        mark("start", "start")
        beat(0.8)
        mark("save")
        let row = BattyUITestHarness.sessionRow(named: "acme-web", in: app)
        row.rightClick()
        let saveItem = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Save as Project")).firstMatch
        XCTAssertTrue(saveItem.waitForExistence(timeout: 5), "no Save as Project… in the Session menu")
        saveItem.click()
        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "Save as Project did not open the editor")
        beat(1.0)
        replaceText(in: "project-editor.name", with: "Acme Web", app: app)
        beat(0.6)

        mark("look")
        dismissBanners(in: app)
        click("project-editor.symbol", in: app)
        let filter = element("project-editor.symbol.filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5), "the Symbol picker did not open")
        app.typeText("globe")
        let web = element("project-editor.symbol.web", in: app)
        let named = element("project-editor.symbol.name.globe", in: app)
        XCTAssertTrue(waitFor({ web.exists || named.exists }, timeout: 5), "no globe cell")
        (web.exists ? web : named).click()
        beat(0.3)
        // A click on a cell may choose it and close the picker on its own.
        let choose = element("project-editor.symbol.choose", in: app)
        if filter.exists && choose.exists { choose.click() }
        XCTAssertTrue(waitFor({ !filter.exists }, timeout: 5), "the Symbol picker stayed open")
        beat(0.4)
        click("project-editor.color.teal", in: app)
        beat(0.5)

        click("project-editor.background.edit", in: app)
        let custom = app.buttons["project-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5), "no background sheet")
        custom.click()
        app.buttons["project-background-sheet.choose-image"].click()
        XCTAssertTrue(element("background-images.picker.root", in: app).waitForExistence(timeout: 10), "no image picker")
        let setsTab = app.radioButtons["Background Sets"].firstMatch
        XCTAssertTrue(setsTab.waitForExistence(timeout: 5), "no Background Sets tab")
        setsTab.click()
        let grid = element("background-sets.root", in: app)
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "no Background Sets grid")
        let cell = element("background-sets.cell.\(Self.backgroundStem)", in: app)
        mark("catalog", "speedStart")
        XCTAssertTrue(cell.waitForExistence(timeout: 30), "the built-in catalog never listed \(Self.backgroundStem)")
        mark("catalog", "speedEnd")
        grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        for _ in 0..<40 where !(cell.exists && cell.isHittable) { grid.scroll(byDeltaX: 0, deltaY: -120) }
        cell.doubleClick()
        mark("download", "speedStart")
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 60), "the image picker stayed open")
        let noImage = app.buttons["project-background-sheet.no-image"]
        XCTAssertTrue(waitFor({ noImage.isEnabled }, timeout: 30), "the pick did not set an image")
        mark("download", "speedEnd")
        let opacity = app.sliders["project-background-sheet.image-opacity"]
        XCTAssertTrue(opacity.waitForExistence(timeout: 5), "no Image Opacity slider")
        opacity.adjust(toNormalizedSliderPosition: 0.15)
        beat(0.8)
        app.buttons["project-background-sheet.done"].click()
        beat(0.6)
        chord("s", .command, in: app)
        XCTAssertTrue(waitFor({ ProjectFixture.names(in: self.storeFile).contains("Acme Web") }, timeout: 10), "⌘S did not save Acme Web")
        beat(0.8)
        closeEditor(in: app)

        mark("closed")
        let current = BattyCLI.topology()?.session(sessionID)?.name ?? "acme-web"
        note("saved Session row reads \(current)")
        BattyUITestHarness.sessionRow(named: current, in: app).rightClick()
        let close = app.menuItems.matching(NSPredicate(format: "title == 'Close'")).allElementsBoundByIndex.first { $0.isHittable }
        try XCTUnwrap(close, "no Close in the Session menu").click()
        // `npm run dev` still runs in it.
        let confirm = app.buttons["close-question.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "closing the Session didn't ask about npm run dev")
        beat(0.8)
        confirm.click()
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.session(sessionID) == nil }, "the Session did not close")
        XCTAssertEqual(app.sheets.count, 0, "the question stayed up")
        beat(1.2)
        mark("free", "speedStart")
        BattyCLI.runExpectingSuccess(["project", "edit", "Acme Web", "--startup-command", "npm run dev", "--startup-command", "git status -sb", "--startup-command", "npm test -- --watch"])
        try? FileManager.default.removeItem(atPath: ready)
        XCTAssertTrue(waitFor({ !self.isListening(5173) }, timeout: 20), "the old dev server kept port 5173")
        mark("free", "speedEnd")

        mark("open")
        click("session-sidebar.open-project-button", in: app)
        XCTAssertTrue(element("project-picker.root", in: app).waitForExistence(timeout: 10), "the Open Project picker did not appear")
        beat(0.5)
        filterPicker(to: "Acme Web", typing: "acme", in: app)
        beat(0.5)
        pressReturn(in: app)
        let trust = element("project-startup-trust", in: app)
        XCTAssertTrue(trust.waitForExistence(timeout: 10), "no startup-command trust sheet")
        XCTAssertTrue(element("project-startup-trust.command.1", in: app).label.hasSuffix("$ npm run dev"), "slot 1 is not npm run dev")
        XCTAssertTrue(element("project-startup-trust.command.3", in: app).label.hasSuffix("$ npm test -- --watch"), "slot 3 is not the tests")
        beat(1.2)
        click("project-startup-trust.run", in: app)
        let reopened = try XCTUnwrap(waitForSessions(named: "Acme Web").first, "Acme Web did not reopen")
        XCTAssertNotNil(BattyCLI.waitForTopology(timeout: 20) { $0.session(reopened.id)?.visiblePanes.count == 5 }, "the Project did not reopen with five Panes")
        waitForRowIcon("Acme Web", "globe", in: app)
        mark("devlog", "speedStart")
        XCTAssertTrue(waitFor({ FileManager.default.fileExists(atPath: ready) }, timeout: 30), "the reopened dev server never listened")
        mark("devlog", "speedEnd")
        beat(1.5)
        mark("poster", "poster")
        beat(1.0)

        mark("rail")
        chord("b", [.command, .option], in: app)
        beat(2.8)
        mark("end", "end")
    }

    // MARK: - 03 Agents

    @MainActor
    func testClip03Agents() throws {
        let proceed = BattyUITestHarness.sentinelPath(named: "agent-continue")
        let app = try launchScene("03-agents", environment: ["DEMO_AGENT_CONTINUE_FILE": proceed])
        defer { app.terminate() }

        let acme = try acmeSession(in: app)
        let sessionID = acme.session.id
        let agent = acme.paneID
        freePort5173(pane: agent, app: app)
        run("agent", pane: agent, app: app)
        beat(1.5)

        mark("start", "start")
        beat(0.8)
        mark("setup")
        chord(",", .command, in: app)
        let advanced = app.toolbars.buttons["Advanced"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 10), "Settings did not open")
        advanced.click()
        let host = app.descendants(matching: .any)["settings.agents.host.claude-code"]
        XCTAssertTrue(host.waitForExistence(timeout: 10), "Settings lists no Claude Code host")
        let settingsWindow = app.windows.containing(.any, identifier: "settings.agents.install").firstMatch
        settingsWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).hover()
        let checkbox = app.checkBoxes["settings.agents.host.claude-code.checkbox"]
        XCTAssertTrue(checkbox.waitForExistence(timeout: 5), "Claude Code is not selectable (no ~/.claude?)")
        for _ in 0..<20 where !checkbox.isHittable { settingsWindow.scroll(byDeltaX: 0, deltaY: -80) }
        beat(0.6)
        checkbox.click()
        beat(0.5)
        let install = app.buttons["settings.agents.install"]
        XCTAssertTrue(waitFor({ install.isEnabled }, timeout: 5), "Install Selected… stayed disabled")
        install.click()
        let cancel = app.buttons["settings.agents.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "no install preview sheet")
        beat(2.0)
        cancel.click()
        beat(0.4)
        chord("w", .command, in: app)
        XCTAssertTrue(waitFor({ !host.exists }, timeout: 5), "Settings stayed open")
        beat(0.4)

        mark("ask")
        BattyScreen.terminalPane(agent, in: app).click()
        let before = paneIDs(in: sessionID)
        mark("typing", "speedStart")
        submit("Run the tests in a split and let me know when they finish.", in: app)
        mark("typing", "speedEnd")
        beat(0.4)

        let testPane = BattyCLI.waitForTopology(timeout: 15) { topology in
            (topology.session(sessionID)?.panes.map(\.id).filter { !before.contains($0) }.isEmpty == false)
        }?.session(sessionID)?.panes.map(\.id).first { !before.contains($0) }
        XCTAssertNotNil(testPane, "the agent opened no test Pane")
        mark("split")
        // Back to the conversation, so the test Pane is unfocused when it rings and its
        // Bell Feed row is kept as unseen.
        BattyScreen.terminalPane(agent, in: app).click()
        beat(1.5)

        mark("tests", "speedStart")
        let rang = waitFor({
            guard let json = CLITopology.jsonObject(in: BattyCLI.run(["bell", "list", "--json"]).output),
                  let entries = json["entries"] as? [Any] else { return false }
            return !entries.isEmpty
        }, timeout: 60)
        mark("tests", "speedEnd")
        XCTAssertTrue(rang, "the --notify row never reached the Bell Feed")
        beat(1.0)
        mark("bell")
        BattyScreen.openBellFeed(in: app)
        XCTAssertNotNil(BattyScreen.elements(withPrefix: "bell-feed-entry.", in: app).first, "the Bell Feed has no row")
        mark("poster", "poster")
        beat(2.2)
        key(.escape, in: app)
        beat(0.4)

        mark("server")
        BattyScreen.terminalPane(agent, in: app).click()
        mark("typing2", "speedStart")
        submit("Start the dev server.", in: app)
        mark("typing2", "speedEnd")
        mark("serverwait", "speedStart")
        let listening = waitFor({
            guard let json = CLITopology.jsonObject(in: BattyCLI.run(["server", "list", "--json"]).output),
                  let servers = json["servers"] as? [[String: Any]] else { return false }
            return servers.contains { ($0["name"] as? String) == "acme-web" && ($0["state"] as? String) == "listening" }
        }, timeout: 60)
        mark("serverwait", "speedEnd")
        XCTAssertTrue(listening, "acme-web never listed as listening")
        beat(1.0)
        let servers = app.descendants(matching: .any)["toolbar.servers"].firstMatch
        XCTAssertTrue(servers.waitForExistence(timeout: 10), "no Servers toolbar button")
        servers.click()
        let rowMenu = app.descendants(matching: .any)["servers.row-menu"].firstMatch
        XCTAssertTrue(rowMenu.waitForExistence(timeout: 10), "no server row")
        beat(1.0)
        rowMenu.click()
        XCTAssertTrue(app.descendants(matching: .any)["servers.row.stop"].firstMatch.waitForExistence(timeout: 5), "no Stop in the server menu")
        for item in ["servers.row.tailnet-share", "servers.row.tailnet-unshare", "servers.row.tailnet-adopted"] {
            XCTAssertFalse(app.descendants(matching: .any)[item].exists, "\(item) is on camera")
        }
        beat(1.8)
        key(.escape, in: app)
        beat(0.2)
        key(.escape, in: app)
        beat(0.6)

        mark("tidy")
        FileManager.default.createFile(atPath: proceed, contents: Data())
        if let testPane {
            XCTAssertNotNil(BattyCLI.waitForTopology(timeout: 15) { $0.session(sessionID)?.pane(testPane) == nil }, "the agent did not close its test Pane")
        }
        beat(2.5)
        mark("end", "end")
    }

    // MARK: - Hero screenshot (#1031)

    private struct HeroProject {
        let name: String
        let slug: String
        let symbol: String
        let color: Int
    }

    private static let heroProjects = [
        HeroProject(name: "Storefront", slug: "demo/storefront", symbol: "cart.fill", color: 1),
        HeroProject(name: "Payments API", slug: "demo/payments-api", symbol: "creditcard.fill", color: 2),
        HeroProject(name: "Mobile App", slug: "demo/mobile-app", symbol: "iphone", color: 8),
        HeroProject(name: "Docs Site", slug: "demo/docs-site", symbol: "book.fill", color: 7),
        HeroProject(name: "Infrastructure", slug: "demo/infrastructure", symbol: "server.rack", color: 6),
        HeroProject(name: "Design Tokens", slug: "demo/design-tokens", symbol: "paintpalette.fill", color: 3),
    ]

    /// Image opacities to photograph, in percent, and the frames taken of each view.
    private static let heroOpacities = [80, 100]
    private static let heroFrames = 4

    /// "Golden Gate from Battery Spencer" from the San Francisco Background Set, as exported
    /// into the guest. `--background-set` needs the catalog, which a fresh guest hasn't loaded.
    private static let heroImage = "\(home)/src/Batty/website/backgrounds/san-francisco/04-golden-gate-battery-spencer.png"

    /// The website and README screenshot, taken with `tools/demo/make-hero.sh record`. It
    /// attaches `hero.<symbols|names|phone>.o<opacity>.<n>` PNGs and `hero.info.json`. Not a
    /// clip: it has its own gate, so recording the whole class skips it.
    @MainActor
    func testHeroShot() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BATTY_UI_HERO"] == "1", "testHeroShot runs only when tools/run-ui-tests-vm.sh is given its name in demo mode")

        let readyDirectory = try makeDirectory("hero-ready")
        let app = try launchScene(
            "hero",
            projects: Self.heroProjects.map(heroRecord),
            theme: nil,
            environment: ["DEMO_HERO_READY_DIR": readyDirectory.path],
            extraArguments: ["-co.sstools.Batty.fontSize", "15", "-co.sstools.Batty.systemNotifications", "NO", "-AppleShowScrollBars", "WhenScrolling"],
            minimumWidth: 1100
        )
        defer { app.terminate() }

        let launchSessions = BattyCLI.topology()?.sessions.map(\.id) ?? []
        var sessionIDs: [String: UUID] = [:]
        for project in Self.heroProjects {
            BattyCLI.runExpectingSuccess(["project", "open", project.name, "--json"])
            sessionIDs[project.name] = try XCTUnwrap(waitForSessions(named: project.name).first).id
        }
        for id in launchSessions { closeSession(id) }
        for project in Self.heroProjects { waitForRowIcon(project.name, project.symbol, in: app) }

        let infrastructure = try XCTUnwrap(sessionIDs["Infrastructure"].flatMap { BattyCLI.topology()?.session($0) })
        let load = try XCTUnwrap(BattyCLI.runExpectingSuccess([
            "pane", "split", "--pane", infrastructure.focusedPaneID.uuidString,
            "--command", "\(Self.home)/.local/bin/node \(Self.home)/.local/bin/hero-load.mjs",
        ]).ids.last, "the load Pane printed no id")
        defer { BattyCLI.closeFixturePane(load) }

        let storefrontID = try XCTUnwrap(sessionIDs["Storefront"])
        BattyUITestHarness.sessionRow(named: "Storefront", in: app).click()
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.selectedSessionID == storefrontID }, "Storefront was not selected")
        let panes = try XCTUnwrap(BattyCLI.topology()?.session(storefrontID)).panes
        XCTAssertEqual(panes.map(\.kind), ["terminal", "system-metrics", "terminal"])
        let (main, metrics, docs) = (panes[0].id, panes[1].id, panes[2].id)

        BattyCLI.runExpectingSuccess(["background", "apply", "--pane", main.uuidString, "--opacity", String(Self.heroOpacities[0]), "--background-file", Self.heroImage])
        for (pane, agent) in [(docs, "docs"), (main, "checkout")] { runHeroAgent(agent, pane: pane, ready: readyDirectory, app: app) }
        let reprint = { (agent: String, pane: UUID) in
            BattyScreen.terminalPane(pane, in: app).click()
            self.key(.return, in: app)
            self.runHeroAgent(agent, pane: pane, ready: readyDirectory, app: app)
        }

        let payments = try XCTUnwrap(sessionIDs["Payments API"].flatMap { BattyCLI.topology()?.session($0) }?.panes.first)
        BattyCLI.runExpectingSuccess(["notify", "--tab", payments.activeTabID.uuidString, "--title", "Tests passed"])
        XCTAssertTrue(waitFor({ self.heroUnseen(in: app) == ["Payments API": "1 unseen"] }, timeout: 10), "expected one unseen bell, on Payments API: \(heroUnseen(in: app))")
        beat(8)

        var shots: [[String: Any]] = []
        var nodeIsOnTop = false
        for opacity in Self.heroOpacities {
            BattyCLI.runExpectingSuccess(["background", "apply", "--pane", main.uuidString, "--opacity", String(opacity)])
            for style in ["symbols", "names"] {
                try setHeroSidebar(style, in: app)
                // Resizing a terminal pulls lines from before the script into view, so print again.
                reprint("docs", docs)
                reprint("checkout", main)
                scrollMetricsToCores(in: app)
                if shots.isEmpty { nodeIsOnTop = sortProcessesByCPU(in: app) }
                shots += try photographHero("\(style).o\(opacity)", focusing: main, in: app)
                assertOnlyCoresAndBelow(in: app)
            }
        }

        try setHeroSidebar("symbols", in: app)
        for pane in [metrics, docs] { BattyCLI.runExpectingSuccess(["pane", "hide", "--pane", pane.uuidString]) }
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.session(storefrontID)?.visiblePanes.map(\.id) == [main] }, "the right-hand Panes did not hide")
        resizeHeroWindow(to: CGSize(width: 660, height: 770), in: app)
        reprint("checkout", main)
        for opacity in Self.heroOpacities {
            BattyCLI.runExpectingSuccess(["background", "apply", "--pane", main.uuidString, "--opacity", String(opacity)])
            shots += try photographHero("phone.o\(opacity)", focusing: main, in: app)
        }

        let info: [String: Any] = ["shots": shots, "notes": notes]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "hero.info.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(nodeIsOnTop, "the process list was not sorted by CPU with node on top: \(notes)")
    }

    /// Storefront holds the shot's three Panes; the others are plain terminals. The main Pane's
    /// background has a position and no image, because `background apply` can't set a position
    /// but keeps an existing one.
    private func heroRecord(_ project: HeroProject) -> [String: Any] {
        var layout = ProjectFixture.terminal()
        if project.name == "Storefront" {
            var main = ProjectFixture.terminal([ProjectFixture.tab("checkout agent")])
            if var pane = main["pane"] as? [String: Any] {
                pane["background"] = ["fit": "cover", "position": "bottom-right"]
                main["pane"] = pane
            }
            layout = ProjectFixture.split("horizontal", [
                main,
                ProjectFixture.split("vertical", [ProjectFixture.view("system-metrics"), ProjectFixture.terminal([ProjectFixture.tab("docs agent")])]),
            ])
        }
        var record = ProjectFixture.project(name: project.name, root: repo(project.slug), layout: layout, color: project.color, symbolName: project.symbol)
        if project.name == "Storefront", var stored = record["layout"] as? [String: Any] {
            stored["splitFractions"] = [[0.66, 0.34], [0.45, 0.55]]
            record["layout"] = stored
        }
        record["paneListExpanded"] = false
        return record
    }

    /// Each Session row's unseen count, for the rows that have one.
    @MainActor
    private func heroUnseen(in app: XCUIApplication) -> [String: String] {
        var result: [String: String] = [:]
        for project in Self.heroProjects {
            let value = BattyUITestHarness.sessionRow(named: project.name, in: app).value as? String ?? ""
            if let part = value.components(separatedBy: ", ").first(where: { $0.hasSuffix(" unseen") }) { result[project.name] = part }
        }
        return result
    }

    /// Prints one of the scripted exchanges and waits until all of it is out.
    @MainActor
    private func runHeroAgent(_ agent: String, pane: UUID, ready: URL, app: XCUIApplication) {
        let signal = ready.appending(path: agent)
        try? FileManager.default.removeItem(at: signal)
        run("hero-agent \(agent)", pane: pane, app: app)
        XCTAssertTrue(waitFor({ FileManager.default.fileExists(atPath: signal.path) }, timeout: 20), "hero-agent \(agent) never printed its text")
    }

    /// The list opens sorted by memory; by CPU the running work is on top.
    /// Returns whether it is, so a miss is reported after the frames are saved.
    @MainActor
    private func sortProcessesByCPU(in app: XCUIApplication) -> Bool {
        let pane = element("system-metrics-pane", in: app)
        let header = pane.descendants(matching: .any).matching(NSPredicate(format: "label == 'CPU' OR value == 'CPU'")).firstMatch
        guard header.waitForExistence(timeout: 5) else { note("no CPU column header"); return false }
        header.click()
        let node = heroText("node", in: app)
        let onTop = waitFor({ node.exists && node.frame.intersects(pane.frame) && node.frame.minY - header.frame.maxY < 40 }, timeout: 15)
        note("node at \(node.exists ? node.frame : .zero), CPU header at \(header.frame)")
        return onTop
    }

    @MainActor
    private func setHeroSidebar(_ style: String, in app: XCUIApplication) throws {
        let isWanted = { (BattyUITestHarness.sidebarWidth(in: app) ?? 0) < 120 ? style == "symbols" : style == "names" }
        if !isWanted() { chord("b", [.command, .option], in: app) }
        XCTAssertTrue(waitFor(isWanted, timeout: 10), "the Sidebar never showed \(style): \(BattyUITestHarness.sidebarWidth(in: app) ?? -1)")
        beat(1)
    }

    @MainActor
    private func heroText(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", text, text)).firstMatch
    }

    /// Scrolls System Metrics until its per-core section is at the top, which puts the CPU
    /// temperature and fan tiles, empty in a VM, above the edge.
    @MainActor
    private func scrollMetricsToCores(in app: XCUIApplication) {
        let pane = element("system-metrics-pane", in: app)
        let title = heroText("PER-CORE UTILIZATION", in: app)
        XCTAssertTrue(title.waitForExistence(timeout: 20), "System Metrics never showed the per-core section")
        pane.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        var gap = title.frame.minY - pane.frame.minY
        for _ in 0..<40 where !(4...11).contains(gap) {
            let distance = gap - 8
            pane.scroll(byDeltaX: 0, deltaY: -(abs(distance) > 60 ? distance / 2 : distance.rounded(.awayFromZero)))
            beat(0.3)
            gap = title.frame.minY - pane.frame.minY
        }
        note("per-core section \(gap) pt below the top of System Metrics")
        XCTAssertTrue((4...12).contains(gap), "the per-core section is \(gap) pt below the top of System Metrics")
    }

    @MainActor
    private func assertOnlyCoresAndBelow(in app: XCUIApplication) {
        let visible = element("system-metrics-pane", in: app).frame
        for tile in ["CPU TEMPERATURE", "FAN"] {
            let label = heroText(tile, in: app)
            XCTAssertFalse(label.exists && label.frame.intersects(visible), "the \(tile) tile is in the shot")
        }
        XCTAssertTrue(heroText("PER-CORE UTILIZATION", in: app).frame.intersects(visible), "the per-core section is not in the shot")
    }

    /// Drags the Window's lower-right corner; the CLI has no verb for a Window's size.
    @MainActor
    private func resizeHeroWindow(to size: CGSize, in app: XCUIApplication) {
        let window = app.windows.firstMatch
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -3, dy: -3))
        let target = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: size.width - 3, dy: min(size.height, window.frame.height) - 3))
        corner.press(forDuration: 0.3, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.5)
        beat(1.5)
        note("phone window \(window.frame)")
        XCTAssertLessThan(window.frame.width, 760, "the Window did not get narrower")
    }

    /// Focuses `pane`, moves the pointer off the Window and takes the frames. The pause comes
    /// first because accessibility queries raise the CPU use of Batty and of this test runner,
    /// which System Metrics would show.
    @MainActor
    private func photographHero(_ name: String, focusing pane: UUID, in app: XCUIApplication) throws -> [[String: Any]] {
        dismissBanners(in: app)
        BattyScreen.terminalPane(pane, in: app).click()
        let window = app.windows.firstMatch
        let size = window.frame.size
        app.menuBars.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)).hover()
        beat(4)
        var shots: [[String: Any]] = []
        for index in 1...Self.heroFrames {
            let screenshot = window.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot, quality: .original)
            attachment.name = "hero.\(name).\(index)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let pixels = screenshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width ?? 0
            shots.append(["name": "\(name).\(index)", "windowPoints": [size.width, size.height], "pixelWidth": pixels, "scale": Double(pixels) / size.width])
            beat(2)
        }
        return shots
    }
}
