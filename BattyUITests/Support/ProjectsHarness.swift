// ProjectsHarness.swift

import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Builds `projects.json` content for the Projects UI tests. The UI-test
/// target does not link BattyKit, so the on-disk shape is written by hand:
/// `docs/ui-features.md` (Projects sections) and `Model/Project.swift` define it.
nonisolated enum ProjectFixture {
    static func tab(_ title: String? = nil, directory: String = ".", command: String? = nil) -> [String: Any] {
        var tab: [String: Any] = ["workingDirectory": directory]
        if let title { tab["title"] = title }
        if let command { tab["startupCommand"] = command }
        return tab
    }

    static func terminal(_ tabs: [[String: Any]] = [ProjectFixture.tab()]) -> [String: Any] {
        ["type": "pane", "pane": ["kind": "terminal", "tabs": tabs]]
    }

    static func view(_ kind: String, repository: String? = nil) -> [String: Any] {
        var pane: [String: Any] = ["kind": kind, "tabs": [[String: Any]]()]
        if let repository { pane["repositoryPath"] = repository }
        return ["type": "pane", "pane": pane]
    }

    static func split(_ direction: String, _ children: [[String: Any]]) -> [String: Any] {
        ["type": "split", "direction": direction, "children": children]
    }

    static func project(
        name: String,
        root: URL,
        layout: [String: Any],
        preset: String? = nil,
        runStartupCommands: Bool = false,
        symbol: String? = nil,
        color: Int = 0,
        symbolName: String? = nil,
        lastOpenedAt: String? = nil,
        isShared: Bool? = nil,
        modifiedAt: String? = nil,
        id: UUID = UUID()
    ) -> [String: Any] {
        var layoutObject: [String: Any] = ["root": layout]
        if let preset { layoutObject["preset"] = preset }
        var result: [String: Any] = [
            "id": id.uuidString,
            "name": name,
            "rootPath": root.path,
            "color": color,
            "layout": layoutObject,
            "runStartupCommandsOnOpen": runStartupCommands,
        ]
        if let symbol { result["symbol"] = symbol }
        if let symbolName { result["symbolName"] = symbolName }
        if let lastOpenedAt { result["lastOpenedAt"] = lastOpenedAt }
        if let isShared { result["isShared"] = isShared }
        if let modifiedAt { result["modifiedAt"] = modifiedAt }
        return result
    }

    static func write(_ projects: [[String: Any]], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "projects": projects])
        try data.write(to: file)
    }

    /// The stored Projects, or nil when the file does not exist or cannot be parsed.
    static func read(_ file: URL) -> [[String: Any]]? {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["projects"] as? [[String: Any]]
    }

    static func names(in file: URL) -> [String] {
        (read(file) ?? []).compactMap { $0["name"] as? String }
    }

    /// Every startup command of a stored Project, in Pane and Tab order.
    static func commands(of project: [String: Any]) -> [String] {
        var result: [String] = []
        func walk(_ node: [String: Any]) {
            if let pane = node["pane"] as? [String: Any] {
                for tab in pane["tabs"] as? [[String: Any]] ?? [] {
                    if let command = tab["startupCommand"] as? String { result.append(command) }
                }
            }
            for child in node["children"] as? [[String: Any]] ?? [] { walk(child) }
        }
        if let layout = project["layout"] as? [String: Any], let root = layout["root"] as? [String: Any] { walk(root) }
        return result
    }
}

/// Writes a real PNG the way Batty stores a copy, `<folder>/<digest>/<name>.png`.
/// `name` also varies the pixels, so each fixture gets its own digest.
nonisolated enum BackgroundImageFixture {
    /// The fixture's one fill colour, in sRGB. A test can look for these pixels on screen.
    static func color(named name: String) -> (red: Double, green: Double, blue: Double) {
        let seed = name.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) % 251 }
        return (Double(seed) / 251, 0.4, 0.6)
    }

    static func write(named name: String, in folder: URL) throws -> String {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let color = color(named: name)
        context.setFillColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        let digest = SHA256.hash(data: data as Data).map { String(format: "%02x", $0) }.joined()
        let digestFolder = folder.appending(path: digest)
        try FileManager.default.createDirectory(at: digestFolder, withIntermediateDirectories: true)
        let file = digestFolder.appending(path: "\(name).png")
        try (data as Data).write(to: file)
        return file.path
    }
}

/// Base class for the Projects UI tests: an isolated `projects.json` per
/// test (the app is pointed at it with `BATTY_UI_TEST_PROJECTS_FILE`, which
/// is honored only beside `BATTY_UI_TEST_SCRIPT`), a scratch directory, and
/// the menu, picker, palette and terminal helpers the classes share.
nonisolated class ProjectsUITestCase: XCTestCase {
    static let projectsFileEnvVar = "BATTY_UI_TEST_PROJECTS_FILE"
    static let sidebarIconsEnvVar = "BATTY_UI_TEST_SIDEBAR_ICONS"

    var scratch: URL!
    var storeFile: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        BattyUITestHarness.sweepSentinels()
        scratch = try BattyCLI.makeScratchDirectory()
        storeFile = scratch.appending(path: "store").appending(path: "projects.json")
    }

    override func tearDownWithError() throws {
        BattyUITestHarness.sweepSentinels()
    }

    func makeDirectory(_ name: String, in parent: URL? = nil) throws -> URL {
        let url = (parent ?? scratch).appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Launch

    /// Writes `projects` (when given) to the isolated store, launches Batty
    /// with it, and, unless `connectCLI` is false, connects the embedded CLI
    /// so the topology can be read back.
    @MainActor
    func launchApp(
        projects: [[String: Any]]? = nil,
        script: [[String: Any]] = [],
        connectCLI: Bool = true,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) throws -> (app: XCUIApplication, initial: CLITopology?) {
        if let projects { try ProjectFixture.write(projects, to: storeFile) }
        var environment = [ProjectsUITestCase.projectsFileEnvVar: storeFile.path, Self.sidebarIconsEnvVar: "1"]
        environment.merge(extraEnvironment) { _, new in new }
        let app = BattyUITestHarness.launchBatty(script: script, extraEnvironment: environment, extraArguments: extraArguments)
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "Batty did not open a window")
        if !script.isEmpty {
            XCTAssertNil(BattyUITestHarness.waitForDriverErrors(timeout: 1), "Driver script failed")
        }
        guard connectCLI else { return (app, nil) }
        let (_, initial) = try BattyCLI.connect(to: app, from: type(of: self))
        return (app, initial)
    }

    // MARK: - Menus

    /// Opens a menu bar menu and returns the menu element.
    @MainActor
    func openMenu(_ title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let barItem = app.menuBars.firstMatch.menuBarItems[title]
        XCTAssertTrue(barItem.waitForExistence(timeout: 5), "no \(title) menu", file: file, line: line)
        barItem.click()
        let menu = barItem.menus.firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "the \(title) menu did not open", file: file, line: line)
        return menu
    }

    /// SwiftUI menu items carry no accessibility identifiers, so they are
    /// found by title. Titles use a real ellipsis, so match the prefix.
    @MainActor
    func menuItem(_ prefix: String, in menu: XCUIElement) -> XCUIElement {
        menu.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", prefix)).firstMatch
    }

    /// One query, however many items the menu has; reading each item's title is a
    /// round trip per item.
    @MainActor
    func menuItemCount(startingWith prefix: String, in scope: XCUIElement) -> Int {
        scope.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", prefix)).count
    }

    @MainActor
    func menuTitles(_ menu: XCUIElement) -> [String] {
        menu.menuItems.allElementsBoundByIndex.map(\.title)
    }

    /// Dismisses a menu the caller just opened, one Escape per menu level (2 for a
    /// submenu). The menu bar's items stay in the accessibility tree while their menus
    /// are closed, so "is a menu open" cannot be read back; call it only after opening
    /// one, because with none open Escape would dismiss a sheet instead.
    @MainActor
    func closeMenus(_ app: XCUIApplication, levels: Int = 1) {
        for _ in 0..<levels {
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        }
    }

    /// Palette rows are plain `Text`, which XCUITest exposes through `value`, so label,
    /// value and title are all matched. Shared by the tests that read a row so they
    /// cannot disagree about what a row is.
    @MainActor
    func paletteRows(containing text: String, in app: XCUIApplication) -> XCUIElementQuery {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", text, text, text))
    }

    @MainActor
    func isChecked(_ item: XCUIElement) -> Bool {
        if item.isSelected { return true }
        if let number = item.value as? NSNumber { return number.intValue == 1 }
        if let text = item.value as? String { return text == "\u{2713}" || text == "1" || text == "on" }
        return false
    }

    /// File > Open Project > <leaf>; returns after the click.
    @MainActor
    func chooseFromOpenProjectSubmenu(_ leaf: String, in app: XCUIApplication) {
        let file = openMenu("File", in: app)
        let submenuItem = file.menuItems["Open Project"]
        XCTAssertTrue(submenuItem.waitForExistence(timeout: 5), "File has no Open Project submenu")
        submenuItem.click()
        let submenu = submenuItem.menus.firstMatch
        XCTAssertTrue(submenu.waitForExistence(timeout: 5), "Open Project did not open")
        let item = menuItem(leaf, in: submenu)
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Open Project has no \(leaf) item: \(menuTitles(submenu))")
        item.click()
    }

    // MARK: - Picker, palette, editor

    @MainActor
    func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        BattyScreen.element(identifier, in: app)
    }

    @MainActor
    func presentPicker(in app: XCUIApplication) {
        presentPickerFromSidebar(in: app)
    }

    /// Clicks the Sidebar footer's Open Project button, which presents the
    /// picker on its own window (no menu, no key-window check).
    @MainActor
    func presentPickerFromSidebar(in app: XCUIApplication) {
        click("session-sidebar.open-project-button", in: app)
        XCTAssertTrue(element("project-picker.root", in: app).waitForExistence(timeout: 10), "the Sidebar Open Project button did not present the picker")
    }

    @MainActor
    func pickerFilterField(in app: XCUIApplication) -> XCUIElement {
        app.textFields["project-picker.filter"]
    }

    /// Types `filter` until it leaves exactly the card for `name`, so the
    /// best match is the selection when Return is pressed.
    @MainActor
    func filterPicker(to name: String, typing filter: String? = nil, in app: XCUIApplication) {
        let field = pickerFilterField(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no picker filter field")
        field.click()
        app.typeText(filter ?? name)
        XCTAssertTrue(element("project-picker.card.\(name)", in: app).waitForExistence(timeout: 5), "no picker card for \(name)")
        XCTAssertTrue(
            waitFor({ BattyScreen.identifiers(withPrefix: "project-picker.card.", in: app).count == 1 }, timeout: 5),
            "the filter did not narrow the picker to \(name): \(BattyScreen.identifiers(withPrefix: "project-picker.card.", in: app))"
        )
    }

    @MainActor
    func pressReturn(in app: XCUIApplication, option: Bool = false) {
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: option ? [.option] : [])
    }

    /// Sidebar Open Project button, filter, Return (Option-Return
    /// for another copy). Waits for the sheet to close.
    @MainActor
    func openThroughPicker(_ name: String, option: Bool = false, in app: XCUIApplication) {
        presentPicker(in: app)
        filterPicker(to: name, in: app)
        pressReturn(in: app, option: option)
        XCTAssertTrue(waitFor({ !self.element("project-picker.root", in: app).exists }, timeout: 10), "the picker did not close after Return")
    }

    /// As `openThroughPicker`, for a Project that a server lists as running: it has a row
    /// under "Running on …" and no card. Return attaches.
    @MainActor
    func attachThroughPicker(_ name: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        presentPicker(in: app)
        XCTAssertTrue(element("project-picker.running-row.\(name)", in: app).waitForExistence(timeout: 10), "no row for the running Project \(name)", file: file, line: line)
        pressReturn(in: app)
        XCTAssertTrue(waitFor({ !self.element("project-picker.root", in: app).exists }, timeout: 10), "the picker did not close after Return", file: file, line: line)
    }

    @MainActor
    func presentOpenQuickly(in app: XCUIApplication) {
        app.typeKey("o", modifierFlags: [.command, .shift])
        XCTAssertTrue(element("open-quickly.root", in: app).waitForExistence(timeout: 10), "Open Quickly did not appear")
    }

    /// With a Project row selected the footer shows `open-quickly.hint`. A Session that carries
    /// the Project's name lists its Tab rows first, so reaching the Project row takes arrow presses.
    @MainActor
    func selectProjectRowInOpenQuickly(_ name: String, in app: XCUIApplication) {
        XCTAssertTrue(element("open-quickly.row.project.\(name)", in: app).waitForExistence(timeout: 5), "no Open Quickly row for Project \(name)")
        for _ in 0..<8 where !element("open-quickly.hint", in: app).exists {
            app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        }
        XCTAssertTrue(element("open-quickly.hint", in: app).waitForExistence(timeout: 5), "the Project row never became the selection")
    }

    /// ⇧⌘O, type `name`, reach the Project row, Return (Option-Return for another copy).
    /// Waits for the sheet to close.
    @MainActor
    func openThroughOpenQuickly(_ name: String, option: Bool = false, in app: XCUIApplication) {
        presentOpenQuickly(in: app)
        app.typeText(name)
        selectProjectRowInOpenQuickly(name, in: app)
        pressReturn(in: app, option: option)
        XCTAssertTrue(waitFor({ !self.element("open-quickly.root", in: app).exists }, timeout: 10), "Open Quickly did not close after Return")
    }

    @MainActor
    func openCommandPalette(in app: XCUIApplication) -> XCUIElement {
        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = element("command-palette.root", in: app)
        XCTAssertTrue(palette.waitForExistence(timeout: 5), "the Command Palette did not open")
        return palette
    }

    @MainActor
    func editorWindow(in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.window(withIdentifier: "project-editor", in: app)
    }

    @MainActor
    func openEditorFromFileMenu(in app: XCUIApplication) {
        chooseFromOpenProjectSubmenu("Projects", in: app)
        XCTAssertTrue(editorWindow(in: app).waitForExistence(timeout: 10), "the Project Editor did not open")
    }

    /// Closes the editor with its window close button. For a clean editor:
    /// a dirty one answers with the unsaved-changes prompt instead.
    @MainActor
    func closeEditor(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let window = editorWindow(in: app)
        let close = window.buttons[XCUIIdentifierCloseWindow]
        XCTAssertTrue(close.waitForExistence(timeout: 5), "the Project Editor has no close button", file: file, line: line)
        close.click()
        XCTAssertTrue(
            waitFor({ !self.editorWindow(in: app).exists }, timeout: 10),
            "the Project Editor did not close",
            file: file,
            line: line
        )
    }

    /// Clicks a saved Project's row in the editor's list and waits for its
    /// fields to load.
    @MainActor
    func selectProjectInEditor(named name: String, in app: XCUIApplication) {
        let row = element("project-editor.list.row.\(name)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "no Projects list row for \(name)")
        row.click()
        let field = element("project-editor.name", in: app)
        XCTAssertTrue(
            waitFor({ field.exists && (field.value as? String) == name }, timeout: 5),
            "the editor did not load \(name)"
        )
    }

    @MainActor
    func assertBrowseState(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            element("project-editor.browse", in: app).waitForExistence(timeout: 5),
            "the Project Editor is not in its browse state", file: file, line: line
        )
    }

    /// Pane > Background Images… for the focused terminal Pane; returns the
    /// picker's root.
    @MainActor
    @discardableResult
    func openPaneBackgroundPicker(in app: XCUIApplication) -> XCUIElement {
        let pane = openMenu("Pane", in: app)
        let item = menuItem("Background Images", in: pane)
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Pane menu has no Background Images item: \(menuTitles(pane))")
        item.click()
        let root = element("background-images.picker.root", in: app)
        XCTAssertTrue(root.waitForExistence(timeout: 5), "Pane > Background Images… did not open the picker")
        return root
    }

    /// The tab the Background Images picker shows, read from content only that tab builds:
    /// a segment reports its state through AXValue, not AXSelected, so `isSelected` is false for both.
    /// nil when neither or both show.
    @MainActor
    func backgroundPickerTab(in app: XCUIApplication) -> BackgroundPickerTab? {
        let sets = element("background-sets.root", in: app).exists
        let mine = element("background-images.add", in: app).exists
        switch (sets, mine) {
        case (true, false): return .backgroundSets
        case (false, true): return .myImages
        default: return nil
        }
    }

    /// Waits up to `timeout` for `backgroundPickerTab == tab`; the failure message names what was seen
    /// and each segment's `value` and `isSelected`.
    @MainActor
    func assertBackgroundPickerTab(_ tab: BackgroundPickerTab, in app: XCUIApplication,
                                   timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) {
        let ok = waitFor({ self.backgroundPickerTab(in: app) == tab }, timeout: timeout)
        let seen = backgroundPickerTab(in: app)?.rawValue ?? "neither or both"
        XCTAssertTrue(ok, "the picker did not open on \(tab.rawValue); saw \(seen) \(segmentState(in: app))", file: file, line: line)
    }

    @MainActor
    private func segmentState(in app: XCUIApplication) -> String {
        [BackgroundPickerTab.myImages, .backgroundSets].map { t in
            let rb = app.radioButtons[t.rawValue].firstMatch
            guard rb.exists else { return "\(t.rawValue): missing" }
            return "\(t.rawValue): value=\(String(describing: rb.value)) isSelected=\(rb.isSelected)"
        }.joined(separator: "; ")
    }

    @MainActor
    func replaceText(in identifier: String, with text: String, app: XCUIApplication) {
        let field = element(identifier, in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no \(identifier)")
        revealInEditorInspector(identifier, in: app)
        field.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText(text)
        XCTAssertTrue(
            waitFor({ (field.value as? String) == text }, timeout: 5),
            "\(identifier) holds \(String(describing: field.value)), expected \(text)"
        )
    }

    /// A Pane card in the editor's preview: a button labelled "Pane <n>: <kind>".
    @MainActor
    func paneCard(_ number: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons["project-editor.pane.\(number)"]
    }

    /// Clicked near the top-left: a center click on Pane 1 in a 2x2 layout did not select it
    /// in the VM (#0484); the top-left lies inside the card whichever frame it reports.
    @MainActor
    func clickPaneCard(_ number: Int, in app: XCUIApplication) {
        let card = paneCard(number, in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 10), "no Pane \(number) card in the editor")
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.15)).click()
    }

    @MainActor
    func click(_ identifier: String, in app: XCUIApplication) {
        let target = element(identifier, in: app)
        XCTAssertTrue(target.waitForExistence(timeout: 10), "no \(identifier)")
        revealInEditorInspector(identifier, in: app)
        target.click()
    }

    /// The Pane inspector scrolls, and lower Tab cards fall below its visible area.
    /// `isHittable` is no guide here: a field clipped by the SwiftUI `ScrollView` still
    /// reports hittable, and the click lands at its unclipped centre, outside the
    /// inspector (#0598). So scroll until the field's frame sits inside the inspector's
    /// frame. A no-op outside the inspector.
    @MainActor
    func revealInEditorInspector(_ identifier: String, in app: XCUIApplication) {
        let inspector = element("project-editor.inspector", in: app)
        guard inspector.exists else { return }
        let target = inspector.descendants(matching: .any)[identifier].firstMatch
        guard target.exists else { return }
        func visible() -> Bool { inspector.frame.insetBy(dx: 0, dy: 4).contains(target.frame) }
        guard !visible() else { return }
        inspector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        for _ in 0..<30 where target.exists && !visible() {
            let below = target.frame.midY > inspector.frame.midY
            inspector.scroll(byDeltaX: 0, deltaY: below ? -60 : 60)
        }
        XCTAssertTrue(
            visible(),
            "\(identifier) at \(target.frame) is still outside the inspector's visible frame \(inspector.frame)"
        )
    }

    // MARK: - Sidebar glyph

    /// The SF Symbol a Sidebar row draws. The row doesn't expose the icon to
    /// accessibility, so the app appends ", icon <symbol>" to the row's value when
    /// `BATTY_UI_TEST_SIDEBAR_ICONS=1`, which `launchApp` sets.
    @MainActor
    func rowIcon(_ title: String, in app: XCUIApplication) -> String? {
        let value = BattyUITestHarness.sessionRow(named: title, in: app).value as? String
        guard let range = value?.range(of: ", icon ") else { return nil }
        return value.map { String($0[range.upperBound...]) }
    }

    @MainActor
    func waitForRowIcon(_ title: String, _ symbol: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: title, in: app).waitForExistence(timeout: 10), "no Sidebar row \(title)", file: file, line: line)
        XCTAssertTrue(
            waitFor({ self.rowIcon(title, in: app) == symbol }, timeout: 10),
            "row \(title) draws \(rowIcon(title, in: app) ?? "nothing"), expected \(symbol)",
            file: file, line: line
        )
    }

    /// The `SessionColor` case a Sidebar row is tinted with, from the
    /// ", tint <name>" part of the row's value that `launchApp` turns on.
    @MainActor
    func rowTint(_ title: String, in app: XCUIApplication) -> String? {
        guard let value = BattyUITestHarness.sessionRow(named: title, in: app).value as? String,
              let range = value.range(of: ", tint ") else { return nil }
        let rest = value[range.upperBound...]
        return String(rest.prefix { $0 != "," })
    }

    @MainActor
    func waitForRowTint(_ title: String, _ tint: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: title, in: app).waitForExistence(timeout: 10), "no Sidebar row \(title)", file: file, line: line)
        XCTAssertTrue(
            waitFor({ self.rowTint(title, in: app) == tint }, timeout: 10),
            "row \(title) is tinted \(rowTint(title, in: app) ?? "nothing"), expected \(tint)",
            file: file, line: line
        )
    }

    /// The fraction of the leftmost `points` of `element` whose pixels differ from the
    /// element's background, sampled from its top-left or top-right corner.
    @MainActor
    func leadingInk(of element: XCUIElement, points: Double, backgroundAtRight: Bool) -> Double? {
        let width = element.frame.width
        guard width > 0, let image = element.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let scale = Double(w) / Double(width)
        let regionWidth = min(w, Int(points * scale))
        // Mid-row, not the corner: a highlighted item (the pointer or keyboard rests on the
        // first one) has rounded corners that are not its fill.
        let backgroundOffset = backgroundAtRight ? ((h / 2) * w + (w - 1)) * 4 : 0
        let background = (0..<3).map { Int(pixels[backgroundOffset + $0]) }
        var inked = 0
        for y in 0..<h {
            for x in 0..<regionWidth {
                let offset = (y * w + x) * 4
                let difference = (0..<3).map { abs(Int(pixels[offset + $0]) - background[$0]) }.max() ?? 0
                if difference > 48 { inked += 1 }
            }
        }
        return Double(inked) / Double(regionWidth * h)
    }

    /// A menu item's check mark sits in its leading column and XCUITest exposes it
    /// neither as a value nor as selection, so it is read from the item's pixels. This
    /// stays as a pixel check (#0484 finding 4): the item is an `NSMenuItem` built by
    /// SwiftUI from a `Toggle`, and its state was not observed in the accessibility tree.
    /// `ProjectFileMenuModel`'s unit tests are the primary coverage of check state.
    @MainActor
    func assertCheckMarks(checked: XCUIElement, unchecked: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard let on = leadingInk(of: checked, points: 20, backgroundAtRight: true),
              let off = leadingInk(of: unchecked, points: 20, backgroundAtRight: true) else {
            return XCTFail("could not read the menu items", file: file, line: line)
        }
        for (name, item) in [("checked-item", checked), ("unchecked-item", unchecked)] {
            let attachment = XCTAttachment(image: item.screenshot().image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertGreaterThan(on, off + 0.02, "the open Project's menu item has no check mark (ink \(on) vs \(off))", file: file, line: line)
    }

    /// The Project part of a Sidebar row's value, such as "Folder" for ", Project, Folder symbol",
    /// or nil when the row is not Project-backed.
    @MainActor
    func rowProjectPart(_ title: String, in app: XCUIApplication) -> String? {
        let value = BattyUITestHarness.sessionRow(named: title, in: app).value as? String
        guard let range = value?.range(of: ", Project, ") else { return nil }
        return value.map { String($0[range.upperBound...].prefix { $0 != "," }) }.flatMap { $0.hasSuffix(" symbol") ? String($0.dropLast(" symbol".count)) : nil }
    }

    /// A Project-backed row's value names its Project's symbol (the folder by default) and
    /// a plain Session's value has no Project part.
    @MainActor
    func assertProjectGlyph(projectRow: String, plainRow: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: projectRow, in: app).waitForExistence(timeout: 10), "no Sidebar row \(projectRow)", file: file, line: line)
        XCTAssertTrue(
            waitFor({ self.rowProjectPart(projectRow, in: app) == "Folder" }, timeout: 10),
            "row \(projectRow) has Project part \(rowProjectPart(projectRow, in: app) ?? "none"), expected Folder",
            file: file, line: line
        )
        waitForRowIcon(projectRow, "folder.fill", in: app, file: file, line: line)
        XCTAssertTrue(BattyUITestHarness.sessionRow(named: plainRow, in: app).exists, "no Sidebar row \(plainRow)", file: file, line: line)
        XCTAssertNil(rowProjectPart(plainRow, in: app), "plain row \(plainRow) claims to be Project-backed", file: file, line: line)
        waitForRowIcon(plainRow, "circle.fill", in: app, file: file, line: line)
    }

    // MARK: - Topology and terminals

    func sessions(named name: String, in topology: CLITopology) -> [CLITopology.Session] {
        topology.sessions.filter { $0.name == name }
    }

    /// The Session titled `name` once exactly `count` exist.
    func waitForSessions(named name: String, count: Int = 1) -> [CLITopology.Session] {
        let topology = BattyCLI.waitForTopology { self.sessions(named: name, in: $0).count == count }
        XCTAssertNotNil(topology, "expected \(count) Session(s) titled \(name); have \(BattyCLI.topology()?.sessions.map(\.name) ?? [])")
        return topology.map { sessions(named: name, in: $0) } ?? []
    }

    func closeSession(_ id: UUID) {
        BattyCLI.runExpectingSuccess(["session", "close", "--session", id.uuidString])
        XCTAssertNotNil(BattyCLI.waitForTopology { $0.session(id) == nil }, "Session \(id) never closed")
    }

    /// Clicks the Pane's terminal and runs `command` in it.
    @MainActor
    func runInTerminal(_ command: String, pane: UUID, app: XCUIApplication) {
        let terminal = BattyScreen.terminalPane(pane, in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "no terminal for Pane \(pane)")
        terminal.click()
        app.typeText(command)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
    }

    /// Proves the Pane's shell reads input by having it create a file the
    /// test waits for.
    @MainActor
    func assertShellResponds(pane: UUID, app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let marker = scratch.appending(path: "alive-\(UUID().uuidString.prefix(8))")
        runInTerminal("touch \(BattyCLI.shellQuoted(marker.path))", pane: pane, app: app)
        XCTAssertTrue(BattyUITestHarness.waitForFile(at: marker.path, timeout: 30), "the shell did not run a typed command", file: file, line: line)
    }
}

enum BackgroundPickerTab: String {
    case myImages = "My Images"
    case backgroundSets = "Background Sets"
}
