// BackgroundCatalogSettingsTests.swift

import XCTest

/// Settings → Appearance → Background Catalogs (#0577), against catalogs
/// served from a local fixture folder. Never the network. What is refused and
/// what each row shows is in the unit tests `BackgroundCatalogsSettingsViewTests`.
nonisolated final class BackgroundCatalogSettingsTests: ProjectsUITestCase {
    private let host = "catalogs.example.com"
    private let setName = "Hosted Harbors"
    private var catalogFolder: URL { scratch.appending(path: "catalog-fixture") }
    private var userURL: String { "https://\(host)/catalog.json" }

    @MainActor
    private func launch() throws -> XCUIApplication {
        try BackgroundCatalogFixture.write(in: catalogFolder)
        let (app, _) = try launchApp(
            projects: [],
            connectCLI: false,
            extraEnvironment: [BackgroundCatalogFixture.envVar: catalogFolder.path]
        )
        return app
    }

    @MainActor
    private func openAppearanceSettings(in app: XCUIApplication) {
        app.typeKey(",", modifierFlags: [.command])
        let appearance = app.toolbars.buttons["Appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 10))
        appearance.click()
        XCTAssertTrue(element("background-catalogs.auto-check", in: app).waitForExistence(timeout: 5), "no Background Catalogs section")
    }

    @MainActor
    private func row(_ url: String, in app: XCUIApplication) -> XCUIElement {
        element("background-catalogs.row.\(url)", in: app)
    }

    @MainActor
    private func add(_ url: String, in app: XCUIApplication) {
        let field = app.textFields["background-catalogs.url-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeKey("a", modifierFlags: [.command])
        field.typeText(url)
        app.buttons["background-catalogs.add"].click()
    }

    /// Every control of the section once.
    @MainActor
    func testAddedCatalogsSetsAppearInBackgroundSets() throws {
        try BackgroundCatalogFixture.writeHostedCatalog(in: catalogFolder, host: host, setName: setName)
        let app = try launch()
        defer { app.terminate() }
        openAppearanceSettings(in: app)
        add("http://\(host)/catalog.json", in: app)
        let error = element("background-catalogs.add-error", in: app)
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.value as? String ?? error.label, "Only https:// URLs can be added")
        add(userURL, in: app)
        XCTAssertTrue(row(userURL, in: app).waitForExistence(timeout: 10), "the catalog was not added")
        app.buttons["appearance-background.choose-image"].click()
        let tab = app.radioButtons["Background Sets"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        assertBackgroundPickerTab(.backgroundSets, in: app)
        XCTAssertTrue(element("background-sets.set.\(setName)", in: app).waitForExistence(timeout: 15), "the added catalog's set is not shown")

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitFor({ !self.element("background-images.picker.root", in: app).exists }, timeout: 5), "the picker stayed open")

        try FileManager.default.removeItem(at: catalogFolder.appending(path: "hosts/\(host)/catalog.json"))
        let status = row(userURL, in: app).staticTexts["background-catalogs.status"]
        row(userURL, in: app).buttons["background-catalogs.check-now"].click()
        XCTAssertTrue(waitFor({ (status.value as? String ?? status.label) == "Not found (404)" }, timeout: 10), "Check Now did not check the catalog")

        row(userURL, in: app).buttons["background-catalogs.remove"].click()
        XCTAssertTrue(waitFor({ !self.row(self.userURL, in: app).exists }, timeout: 10), "the catalog was not removed")
    }
}
