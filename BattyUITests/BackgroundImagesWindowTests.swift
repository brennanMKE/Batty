// BackgroundImagesWindowTests.swift

import XCTest

/// The Background Images picker (#0552), which opens from Pane > Background
/// Images… and each background control's Choose… (#0629: there is no
/// standalone window). The library sits beside the isolated `projects.json`. Assertions go by named cell, never by total count,
/// because the app-wide folder scanned here is the guest's real one.
nonisolated final class BackgroundImagesWindowTests: ProjectsUITestCase {
    private var libraryFolder: URL { storeFile.deletingLastPathComponent().appending(path: "BackgroundImages") }

    @MainActor
    private func pickerRoot(in app: XCUIApplication) -> XCUIElement {
        element("background-images.picker.root", in: app)
    }

    @MainActor
    private func cell(_ name: String, in app: XCUIApplication) -> XCUIElement {
        element("background-images.cell.\(name)", in: app)
    }

    /// Share of the cell's pixels showing the fixture's own colour, read in sRGB. A
    /// placeholder or a "Can't be used" cell is grey and white, so this is near zero
    /// until that image's thumbnail has been drawn.
    @MainActor
    private func pictureCoverage(of cell: XCUIElement, name: String) -> Double {
        guard let image = cell.screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return 0 }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let color = BackgroundImageFixture.color(named: name)
        let expected = [color.red, color.green, color.blue].map { Int($0 * 255) }
        var matching = 0
        for offset in stride(from: 0, to: pixels.count, by: 4)
        where (0..<3).allSatisfy({ abs(Int(pixels[offset + $0]) - expected[$0]) <= 25 }) {
            matching += 1
        }
        return Double(matching) / Double(width * height)
    }

    /// Goes by pixels because XCUITest sees no value on the cell, a `.contain` container
    /// that it reads as a bare Group. The thumbnail fills over half the cell, so a quarter
    /// can't be met by a stray outline or highlight.
    @MainActor
    private func waitForPicture(_ name: String, in app: XCUIApplication) {
        let cell = cell(name, in: app)
        XCTAssertTrue(cell.waitForExistence(timeout: 10), "no cell for \(name)")
        var coverage = 0.0
        let drawn = waitFor({
            coverage = self.pictureCoverage(of: cell, name: name)
            return coverage > 0.25
        }, timeout: 10)
        XCTAssertTrue(drawn, "\(name) never showed a picture: \(coverage) of the cell has its colour")
    }

    @MainActor
    private func openSettingsAppearance(in app: XCUIApplication) {
        app.typeKey(",", modifierFlags: [.command])
        let appearance = app.toolbars.buttons["Appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 10))
        appearance.click()
    }

    @MainActor
    private func openPaneSheet(in app: XCUIApplication) {
        openPaneSheetAsItIs(in: app)
        XCTAssertEqual(app.buttons["pane-background-sheet.follow"].value as? String, "selected", "the Pane has a background of its own already")
        app.buttons["pane-background-sheet.custom"].click()
    }

    /// The Pane's row stays open in the Sidebar for the next step.
    @MainActor
    private func openPaneSheetAsItIs(in app: XCUIApplication) {
        let custom = app.buttons["pane-background-sheet.custom"]
        XCTAssertTrue(waitFor({ !custom.exists }, timeout: 5), "the Pane's sheet is still open")
        let gear = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pane-background-settings.'")).firstMatch
        if !gear.exists {
            let disclosure = app.descendants(matching: .disclosureTriangle).firstMatch
            XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
            disclosure.click()
        }
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        gear.click()
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
    }

    /// Done is disabled while an image is still being copied.
    @MainActor
    private func closePaneSheet(in app: XCUIApplication) {
        let done = app.buttons["pane-background-sheet.done"]
        XCTAssertTrue(waitFor({ done.isEnabled }, timeout: 10), "the image was never copied")
        done.click()
        XCTAssertTrue(waitFor({ !done.exists }, timeout: 5), "Done did not close the Pane's sheet")
    }

    /// Gives up the background a step gave the Pane.
    @MainActor
    private func followAgain(in app: XCUIApplication) {
        openPaneSheetAsItIs(in: app)
        let follow = app.buttons["pane-background-sheet.follow"]
        follow.click()
        XCTAssertTrue(waitFor({ follow.value as? String == "selected" }, timeout: 5), "the Pane doesn't follow again")
        closePaneSheet(in: app)
    }

    @MainActor
    private func donePicking(in app: XCUIApplication) {
        app.buttons["background-images.picker.done"].click()
        XCTAssertTrue(waitFor({ !self.pickerRoot(in: app).exists }, timeout: 5), "Done did not close the picker")
    }

    /// `images` are written to the library before each launch. At most three,
    /// one row of the grid: a picture is looked for on the screen.
    @MainActor
    private func sharedLaunch(images: [String]) -> SharedLaunch {
        SharedLaunch(self) {
            for name in images { _ = try BackgroundImageFixture.write(named: name, in: self.libraryFolder) }
            return try self.launchApp(projects: [], connectCLI: false).app
        }
    }

    @MainActor
    private func expectPicker(in app: XCUIApplication) {
        XCTAssertTrue(element("background-images.picker.root", in: app).waitForExistence(timeout: 5), "Choose did not open the picker")
    }

    /// The picker opens on Background Sets unless the current image is in
    /// My Images. The grid focuses itself when it appears.
    @MainActor
    private func showMyImages(in app: XCUIApplication) {
        let tab = app.radioButtons["My Images"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5), "no My Images tab")
        tab.click()
    }

    // MARK: - Entry points

    /// Each step starts with a Pane that follows, and ends so.
    @MainActor
    func testPickingAnImageForAPane() throws {
        let shared = sharedLaunch(images: ["Harbor-menu", "Harbor-pane", "Harbor-single"])
        defer { shared.end() }
        shared.step("PaneMenuOpensThePickerAndPickingSetsThePanesImage", paneMenuOpensThePickerAndPickingSetsThePanesImage)
        shared.step("PaneChooseOpensThePickerAndPickingSetsTheImage", paneChooseOpensThePickerAndPickingSetsTheImage)
        shared.step("PickerOffersAddFromFileAndDoneLeavesTheImageAlone", pickerOffersAddFromFileAndDoneLeavesTheImageAlone)
        shared.step("SingleClickAppliesTheImageAndKeepsThePickerOpen", singleClickAppliesTheImageAndKeepsThePickerOpen)
        shared.step("GearSheetCancelRevertsAnImageAppliedFromThePicker", gearSheetCancelRevertsAnImageAppliedFromThePicker)
        shared.step("DoubleClickPicksTheImageAndClosesThePicker", doubleClickPicksTheImageAndClosesThePicker)
    }

    @MainActor
    private func paneMenuOpensThePickerAndPickingSetsThePanesImage(_ app: XCUIApplication) throws {
        let file = openMenu("File", in: app)
        XCTAssertTrue(file.menuItems["Open Project"].waitForExistence(timeout: 5))
        XCTAssertFalse(menuItem("Background Images", in: file).exists, "File has Background Images: \(menuTitles(file))")
        closeMenus(app)
        openPaneBackgroundPicker(in: app)
        showMyImages(in: app)
        waitForPicture("Harbor-menu", in: app)
        cell("Harbor-menu", in: app).doubleClick()
        XCTAssertTrue(waitFor({ !self.pickerRoot(in: app).exists }, timeout: 10), "the picker stayed open")
        openPaneSheetAsItIs(in: app)
        let custom = app.buttons["pane-background-sheet.custom"]
        XCTAssertEqual(custom.value as? String, "selected", "the Pane still follows")
        XCTAssertTrue(waitFor({ app.buttons["pane-background-sheet.no-image"].isEnabled }, timeout: 10), "the pick did not set the Pane's image")
        closePaneSheet(in: app)
        followAgain(in: app)
    }

    // MARK: - Keys, and removing images

    private func libraryPath(of name: String) -> String? {
        let files = FileManager.default.enumerator(at: libraryFolder, includingPropertiesForKeys: nil)
        return files?.lazy.compactMap { $0 as? URL }.first { $0.lastPathComponent == "\(name).png" }?.path
    }

    /// The first step needs the first open of a launch.
    @MainActor
    func testKeysAndRemovingInMyImages() throws {
        let shared = sharedLaunch(images: ["Harbor-remove", "Harbor-delete", "Harbor-return"])
        defer { shared.end() }
        shared.step("ArrowKeySelectsACellOnTheFirstOpen", arrowKeySelectsACellOnTheFirstOpen)
        shared.step("RemovingAnUnusedImageRemovesItsCell", removingAnUnusedImageRemovesItsCell)
        shared.step("DeleteKeyRemovesTheSelectedImageInThePicker", deleteKeyRemovesTheSelectedImageInThePicker)
        shared.step("ReturnPicksTheSelectedImageAndClosesThePicker", returnPicksTheSelectedImageAndClosesThePicker)
    }

    /// A click picks, so the context menu is how a pointer removes an image.
    @MainActor
    private func removingAnUnusedImageRemovesItsCell(_ app: XCUIApplication) throws {
        let path = try XCTUnwrap(libraryPath(of: "Harbor-remove"), "the image is gone already")
        openPaneBackgroundPicker(in: app)
        showMyImages(in: app)
        waitForPicture("Harbor-remove", in: app)
        cell("Harbor-remove", in: app).rightClick()
        let remove = app.menuItems["Remove…"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "the cell has no Remove… menu item")
        remove.click()
        let confirm = app.buttons["background-images.confirm-remove"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(waitFor({ !self.cell("Harbor-remove", in: app).exists }, timeout: 10), "the cell stayed")
        XCTAssertTrue(pickerRoot(in: app).exists, "the picker closed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        donePicking(in: app)
    }

    @MainActor
    private func deleteKeyRemovesTheSelectedImageInThePicker(_ app: XCUIApplication) throws {
        let path = try XCTUnwrap(libraryPath(of: "Harbor-delete"), "the image is gone already")
        openPaneBackgroundPicker(in: app)
        showMyImages(in: app)
        waitForPicture("Harbor-delete", in: app)
        requestRemoval(of: "Harbor-delete", in: app) { app.typeKey(.delete, modifierFlags: []) }
        let confirm = app.buttons["background-images.confirm-remove"]
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitFor({ !confirm.exists }, timeout: 5), "the dialog stayed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Escape removed the image")
        // Escape kept it selected, so Remove… asks about the same image.
        app.buttons["background-images.remove"].click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Remove… asked nothing")
        confirm.click()
        XCTAssertTrue(waitFor({ !self.cell("Harbor-delete", in: app).exists }, timeout: 10), "the cell stayed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        donePicking(in: app)
    }

    /// Selects by arrow key, since a click picks, and asks to remove with
    /// `trigger`. The library holds other images, also the guest's own, so the
    /// arrow keys go on until the cell of `name` is selected; no question comes up
    /// on the way, after which the grid might not have the keyboard. The step
    /// count only bounds a regression. Returns with the dialog for `name` up.
    @MainActor
    private func requestRemoval(of name: String, in app: XCUIApplication, using trigger: () -> Void) {
        let confirm = app.buttons["background-images.confirm-remove"]
        let title = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", "Remove \(name)?", "Remove \(name)?")).firstMatch
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(waitFor({ app.buttons["background-images.remove"].isEnabled }, timeout: 5), "the arrow key selected nothing")
        guard selectWithArrowKeys(name, in: app) else {
            XCTFail("the arrow keys never reached \(name)")
            return
        }
        trigger()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Remove asked nothing")
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the question is not about \(name)")
    }

    /// The guest's app-wide folder may put another image first. Right Arrow
    /// stops at the last cell, so check before each press.
    @MainActor
    private func selectWithArrowKeys(_ name: String, in app: XCUIApplication) -> Bool {
        let target = cell(name, in: app)
        for _ in 0..<40 {
            if waitFor({ target.isSelected }, timeout: 1) { return true }
            app.typeKey(.rightArrow, modifierFlags: [])
        }
        return waitFor({ target.isSelected }, timeout: 1)
    }

    /// A fresh launch, so this is the first open: the grid only exists once the
    /// scan has finished, and no click has given it focus.
    @MainActor
    private func arrowKeySelectsACellOnTheFirstOpen(_ app: XCUIApplication) throws {
        openPaneBackgroundPicker(in: app)
        showMyImages(in: app)
        waitForPicture("Harbor-return", in: app)
        let remove = app.buttons["background-images.remove"]
        XCTAssertFalse(remove.isEnabled)
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(waitFor({ remove.isEnabled }, timeout: 5), "the arrow key selected nothing")
        donePicking(in: app)
    }

    // MARK: - Selecting keeps the grid still

    private static let jumpNames = (0..<24).map { String(format: "Jump-%02d", $0) }

    /// 24 images make eight rows at the picker's 3 columns, so the grid scrolls.
    private func seedScrollingLibrary() throws {
        for name in Self.jumpNames {
            _ = try BackgroundImageFixture.write(named: name, in: libraryFolder)
        }
    }

    /// The frame once two reads in a row agree, so a scroll or a jump has settled.
    /// The timeout only bounds a regression.
    @MainActor
    private func settledFrame(of element: XCUIElement) -> CGRect {
        var last = element.frame
        _ = waitFor({
            let now = element.frame
            defer { last = now }
            return now == last
        }, timeout: 3)
        return element.frame
    }

    /// Kept on a pass too, so a run that doesn't reproduce still shows what it measured.
    @MainActor
    private func record(_ label: String, _ before: CGRect, _ after: CGRect) {
        let attachment = XCTAttachment(string: "\(label): before \(before) after \(after)")
        attachment.name = "jump-measure \(label)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The grid lists the newest image first and builds only the cells near
    /// the visible rows, so no one fixture name is sure to exist on open.
    @MainActor
    private func anyJumpCell(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'background-images.cell.Jump-'")).firstMatch
    }

    @MainActor
    private func scrollGridDown(in app: XCUIApplication) {
        let root = pickerRoot(in: app)
        XCTAssertTrue(root.waitForExistence(timeout: 5))
        root.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).hover()
        for _ in 0..<2 { root.scroll(byDeltaX: 0, deltaY: -240) }
        _ = settledFrame(of: anyJumpCell(in: app))
    }

    /// Cells wholly inside the grid: below the picker's title and tabs, above
    /// its bottom bar.
    @MainActor
    private func visibleJumpCells(in app: XCUIApplication) -> [XCUIElement] {
        let frame = pickerRoot(in: app).frame
        let bounds = CGRect(x: frame.minX, y: frame.minY + 100, width: frame.width, height: frame.height - 160)
        return Self.jumpNames.map { cell($0, in: app) }.filter { cell in
            cell.exists && cell.isHittable && bounds.contains(cell.frame)
        }
    }

    /// A click picks and closes the picker, so selection here is by arrow key.
    @MainActor
    func testArrowKeySelectionAfterScrollingKeepsTheGridStill() throws {
        try seedScrollingLibrary()
        let (app, _) = try launchApp(projects: [], connectCLI: false)
        defer { app.terminate() }
        app.activate()
        XCTAssertEqual(app.state, .runningForeground, "Batty is not frontmost")
        openPaneBackgroundPicker(in: app)
        showMyImages(in: app)
        XCTAssertTrue(anyJumpCell(in: app).waitForExistence(timeout: 10), "the grid never showed")
        scrollGridDown(in: app)
        let visible = visibleJumpCells(in: app)
        XCTAssertGreaterThanOrEqual(visible.count, 3, "fewer than three whole cells on screen after scrolling")
        guard visible.count >= 3 else { return }
        let probe = visible[visible.count - 1]
        let firstBefore = settledFrame(of: probe)
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(waitFor({ app.buttons["background-images.remove"].isEnabled }, timeout: 5), "the arrow key selected nothing")
        let firstAfter = settledFrame(of: probe)
        record("first arrow key", firstBefore, firstAfter)
        XCTAssertEqual(firstAfter.minY, firstBefore.minY, accuracy: 1, "the grid moved on the first arrow key")
        let before = settledFrame(of: probe)
        app.typeKey(.rightArrow, modifierFlags: [])
        let after = settledFrame(of: probe)
        record("arrow key", before, after)
        XCTAssertEqual(after.minY, before.minY, accuracy: 1, "the grid moved on an arrow key")
    }

    // MARK: - The picker

    @MainActor
    private func paneChooseOpensThePickerAndPickingSetsTheImage(_ app: XCUIApplication) throws {
        openPaneSheet(in: app)
        let none = app.buttons["pane-background-sheet.no-image"]
        XCTAssertFalse(none.isEnabled)
        app.buttons["pane-background-sheet.choose-image"].click()
        expectPicker(in: app)
        showMyImages(in: app)
        waitForPicture("Harbor-pane", in: app)
        cell("Harbor-pane", in: app).doubleClick()
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5), "the picker stayed open")
        XCTAssertTrue(waitFor({ none.isEnabled }, timeout: 10), "the pick did not set an image")
        // The sheet hands its image to the picker, which opens on it. None is
        // enabled while the image is still being copied, Done isn't.
        XCTAssertTrue(waitFor({ app.buttons["pane-background-sheet.done"].isEnabled }, timeout: 10), "the image was never copied")
        app.buttons["pane-background-sheet.choose-image"].click()
        expectPicker(in: app)
        assertBackgroundPickerTab(.myImages, in: app)
        let picked = cell("Harbor-pane", in: app)
        XCTAssertTrue(waitFor({ picked.exists && picked.isSelected }, timeout: 10), "the Pane's image is not selected")
        app.buttons["background-images.picker.done"].click()
        XCTAssertTrue(waitFor({ !self.pickerRoot(in: app).exists }, timeout: 5))
        closePaneSheet(in: app)
        followAgain(in: app)
    }

    @MainActor
    func testChooseForASessionAndInSettingsOpensThePicker() throws {
        let shared = sharedLaunch(images: [])
        defer { shared.end() }
        shared.step("SessionChooseOpensThePicker", sessionChooseOpensThePicker)
        shared.step("SettingsChooseOpensThePicker", settingsChooseOpensThePicker)
    }

    @MainActor
    private func sessionChooseOpensThePicker(_ app: XCUIApplication) throws {
        XCTAssertFalse(pickerRoot(in: app).exists)
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'session-row.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.rightClick()
        let item = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Set Session Background'")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        let custom = app.buttons["session-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        app.buttons["session-background-sheet.choose-image"].click()
        expectPicker(in: app)
        donePicking(in: app)
        app.buttons["session-background-sheet.cancel"].click()
    }

    @MainActor
    private func settingsChooseOpensThePicker(_ app: XCUIApplication) throws {
        XCTAssertFalse(pickerRoot(in: app).exists)
        openSettingsAppearance(in: app)
        let choose = app.buttons["appearance-background.choose-image"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.click()
        expectPicker(in: app)
    }

    @MainActor
    private func pickerOffersAddFromFileAndDoneLeavesTheImageAlone(_ app: XCUIApplication) throws {
        openPaneSheet(in: app)
        app.buttons["pane-background-sheet.choose-image"].click()
        expectPicker(in: app)
        showMyImages(in: app)
        XCTAssertTrue(app.buttons["background-images.add"].exists)
        app.buttons["background-images.picker.done"].click()
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5))
        XCTAssertFalse(app.buttons["pane-background-sheet.no-image"].isEnabled)
        app.buttons["pane-background-sheet.cancel"].click()
    }

    @MainActor
    private func openPaneChooser(with name: String, in app: XCUIApplication) -> XCUIElement {
        openPaneSheet(in: app)
        let none = app.buttons["pane-background-sheet.no-image"]
        XCTAssertFalse(none.isEnabled)
        app.buttons["pane-background-sheet.choose-image"].click()
        expectPicker(in: app)
        showMyImages(in: app)
        waitForPicture(name, in: app)
        return none
    }

    @MainActor
    private func singleClickAppliesTheImageAndKeepsThePickerOpen(_ app: XCUIApplication) throws {
        let none = openPaneChooser(with: "Harbor-single", in: app)
        let target = cell("Harbor-single", in: app)
        target.click()
        XCTAssertTrue(waitFor({ none.isEnabled }, timeout: 10), "the single click did not apply the image")
        XCTAssertTrue(element("background-images.picker.root", in: app).exists, "the picker closed after a single click")
        XCTAssertTrue(target.isSelected)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5), "Escape did not close the picker")
        XCTAssertTrue(none.isEnabled, "Escape dropped the clicked image")
        closePaneSheet(in: app)
        followAgain(in: app)
    }

    @MainActor
    private func gearSheetCancelRevertsAnImageAppliedFromThePicker(_ app: XCUIApplication) throws {
        let none = openPaneChooser(with: "Harbor-single", in: app)
        cell("Harbor-single", in: app).click()
        XCTAssertTrue(waitFor({ none.isEnabled }, timeout: 10), "the single click did not apply the image")
        app.buttons["background-images.picker.done"].click()
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5))
        app.buttons["pane-background-sheet.cancel"].click()
        let gear = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pane-background-settings.'")).firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        gear.click()
        let custom = app.buttons["pane-background-sheet.custom"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        custom.click()
        XCTAssertFalse(app.buttons["pane-background-sheet.no-image"].isEnabled, "the gear sheet's Cancel kept the image")
        app.buttons["pane-background-sheet.cancel"].click()
    }

    @MainActor
    private func doubleClickPicksTheImageAndClosesThePicker(_ app: XCUIApplication) throws {
        let none = openPaneChooser(with: "Harbor-pane", in: app)
        cell("Harbor-pane", in: app).doubleClick()
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5), "the picker stayed open")
        XCTAssertTrue(waitFor({ none.isEnabled }, timeout: 10), "the pick did not set an image")
        app.buttons["pane-background-sheet.done"].click()
    }

    @MainActor
    private func returnPicksTheSelectedImageAndClosesThePicker(_ app: XCUIApplication) throws {
        let none = openPaneChooser(with: "Harbor-return", in: app)
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(waitFor({ app.buttons["background-images.remove"].isEnabled }, timeout: 5), "the arrow key selected nothing")
        XCTAssertTrue(selectWithArrowKeys("Harbor-return", in: app), "the arrow keys never reached Harbor-return")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5), "Return did not close the picker")
        XCTAssertTrue(waitFor({ none.isEnabled }, timeout: 10), "Return did not set an image")
        app.buttons["pane-background-sheet.done"].click()
    }
}
