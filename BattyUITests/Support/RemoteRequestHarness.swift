// RemoteRequestHarness.swift

import XCTest

/// A request from a program in a remote terminal, as Belfry passes it on, and what the app answered.
/// The stand-in Paired Server (`UITestGatewayRequests` in BattyKit) sends what is written to `folder`.
nonisolated struct RemoteRequestFolder {
    static let kind = "batty/1"
    let folder: URL

    /// Asks as `batty` does in the terminal and returns the request's id.
    @discardableResult
    func ask(_ verb: String, _ arguments: [String: any Sendable] = [:], id: String = UUID().uuidString, from terminal: String = "uitest-asking",
             requester: String? = nil, hold: Bool = false) throws -> String {
        let body: [String: Any] = ["v": 1, "id": UUID().uuidString, "verb": verb, "args": arguments]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        var request: [String: Any] = ["id": id, "token": Self.kind, "body": json, "wait": 120]
        if let requester { request["requester"] = ["pid": 1, "name": requester, "secret": "control"] }
        try write(["terminal": terminal, "hold": hold, "request": request], extension: "send")
        return id
    }

    func askToOpen(_ link: String) throws -> String {
        let id = UUID().uuidString
        try write(["terminal": "uitest-asking", "request": ["id": id, "token": "open/1", "url": link]], extension: "send")
        return id
    }

    /// Belfry's word to go on, for a request sent with `hold`.
    func proceed(_ id: String) throws {
        try write(["terminal": "uitest-asking", "request": ["id": id, "token": Self.kind, "proceed": true]], extension: "send")
    }

    /// `callerGone`: the program stopped. `timedOut`: Belfry gave up waiting.
    func cancel(_ id: String, reason: String) throws {
        try write(["terminal": "uitest-asking", "request": ["id": id, "token": Self.kind, "cancelled": true, "reason": reason]], extension: "send")
    }

    func dropConnection(of terminal: String = "uitest-asking") throws {
        try write(["terminal": terminal], extension: "drop")
    }

    private func write(_ item: [String: Any], extension name: String) throws {
        // Named by time, because the stand-in sends them in the order of their names.
        let file = folder.appending(path: String(format: "%017.6f.", Date().timeIntervalSince1970) + name)
        try JSONSerialization.data(withJSONObject: item).write(to: file, options: .atomic)
    }

    // MARK: - What the app did

    func has(_ id: String, _ answer: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "\(id).\(answer)").path)
    }

    /// The answer `batty` would print, or nil while there is none.
    func answer(to id: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: folder.appending(path: "\(id).done")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func waitForAnswer(to id: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        BattyUITestHarness.waitFor({ answer(to: id) != nil }, timeout: timeout)
        return try XCTUnwrap(answer(to: id), "no answer to the program", file: file, line: line)
    }

    /// Sends one more request, which Batty answers without asking, and waits for the answer: by
    /// then it has dealt with everything sent before. While Batty takes no requests, the request is
    /// a link it never opens, which it declines at once.
    func settle(file: StaticString = #filePath, line: UInt = #line) throws {
        guard RemoteRequestUITestCase.battyTakesRequests else {
            let id = try askToOpen("file:///uitest")
            XCTAssertTrue(BattyUITestHarness.waitFor({ has(id, "declined") }, timeout: 15), "no answer to the link", file: file, line: line)
            return
        }
        let answer = try waitForAnswer(to: ask("id"), file: file, line: line)
        XCTAssertEqual(answer["status"] as? String, "ok", file: file, line: line)
    }

    /// All that reached the server as input of `terminal`.
    func typed(in terminal: String = "uitest-asking") -> String {
        (try? Data(contentsOf: folder.appending(path: "\(terminal).input"))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

/// Base class: a remote Tab that this Mac controls, whose programs can ask for something.
nonisolated class RemoteRequestUITestCase: ProjectsUITestCase {
    /// `RemoteTerminalBridge.takesProgramRequests`: off in 1.6.7.
    static let battyTakesRequests = false
    static let server = "UITest Server"
    static let asking = "uitest-asking"
    static let worker = "uitest-worker"
    /// `UITestGatewayFixture.pin(for: .requests)`.
    static let pin = String(repeating: "5", count: 64)
    static let mark = "A program on UITest Server is asking for permission"

    var requests: RemoteRequestFolder!

    override func setUpWithError() throws {
        try super.setUpWithError()
        requests = RemoteRequestFolder(folder: try makeDirectory("requests"))
    }

    func skipWithoutRequests() throws {
        try XCTSkipUnless(Self.battyTakesRequests, "this version of Batty takes no requests from programs")
    }

    /// Batty with the asking terminal's Tab in front, focused.
    @MainActor
    func launchWithAskingTab(extraArguments: [String] = []) throws -> XCUIApplication {
        let (app, _) = try launchApp(
            projects: [], extraArguments: BattyUITestHarness.remoteTerminalsOptInArguments + extraArguments,
            extraEnvironment: [BattyUITestHarness.fakeGatewayEnvVar: "requests", "BATTY_UI_TEST_REMOTE_REQUESTS": requests.folder.path])
        XCTAssertTrue(app.windows.firstMatch.buttons["toolbar.remote-terminals"].waitForExistence(timeout: 20), "no Remote Terminals toolbar item")
        XCTAssertTrue(BattyUITestHarness.openRemoteTerminals(app).exists, "the Remote Terminals popover did not open")
        let reconnect = element("remote-terminals.row.\(Self.asking)", in: app).buttons["remote-terminals.row.primary"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 10), "no terminal to reconnect")
        reconnect.click()
        XCTAssertTrue(
            waitFor({ self.askingChip(in: app).label.hasPrefix("\(Self.asking), on \(Self.server), controller") }, timeout: 15),
            "no Tab that controls the terminal")
        // The request is taken once the app has the whole screen; this one also proves the path.
        try requests.settle()
        return app
    }

    // MARK: - The Tab

    @MainActor
    func askingChip(in app: XCUIApplication) -> XCUIElement {
        BattyUITestHarness.tabChip(named: Self.asking, in: app)
    }

    @MainActor
    func isMarked(_ app: XCUIApplication) -> Bool {
        askingChip(in: app).label.contains(Self.mark)
    }

    @MainActor
    func waitForMark(_ expected: Bool = true, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitFor({ self.isMarked(app) == expected }, timeout: 10),
                      expected ? "the Tab doesn't say that a program asks" : "the Tab still says that a program asks", file: file, line: line)
    }

    /// Where the bubble is: a chip is one accessibility element, so it has no element of its own.
    /// Its leading inset, the unread dot's place and the space after it, then half of 14 points.
    @MainActor
    func clickBubble(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let chip = askingChip(in: app)
        chip.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 29, dy: 0)).click()
        XCTAssertTrue(allow(in: app).waitForExistence(timeout: 10), "a click on the bubble didn't open the question", file: file, line: line)
    }

    @MainActor
    func reviewFromTheTabsMenu(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        askingChip(in: app).rightClick()
        let item = app.menuItems["tab-context.review-request"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "no Review Request… in the Tab's menu", file: file, line: line)
        item.click()
        XCTAssertTrue(allow(in: app).waitForExistence(timeout: 10), "Review Request… didn't open the question", file: file, line: line)
    }

    /// Clicks into the terminal that shows and returns it.
    @MainActor
    func clickTerminal(in app: XCUIApplication) {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane-terminal.'")).firstMatch.click()
    }

    @MainActor
    func assertTyped(_ text: String, in terminal: String = asking, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitFor({ self.requests.typed(in: terminal).contains(text) }, timeout: 10),
                      "\(terminal) got \(requests.typed(in: terminal).debugDescription), not \(text)", file: file, line: line)
    }

    // MARK: - The question

    @MainActor
    private func button(_ name: String, prefix: String = "remote-request.", in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", prefix, ".\(name)")).firstMatch
    }

    @MainActor func allow(in app: XCUIApplication) -> XCUIElement { button("allow", in: app) }
    @MainActor func decline(in app: XCUIApplication) -> XCUIElement { button("decline", in: app) }
    @MainActor func openLink(in app: XCUIApplication) -> XCUIElement { button("open", prefix: "remote-link-offer.", in: app) }

    /// Every text of the open question, rows included.
    @MainActor
    func questionTexts(in app: XCUIApplication) -> [String] {
        func texts(_ element: any XCUIElementSnapshot) -> [String] {
            [element.label, element.value as? String ?? ""].filter { !$0.isEmpty } + element.children.flatMap(texts)
        }
        return (try? app.popovers.firstMatch.snapshot()).map(texts) ?? []
    }

    @MainActor
    func assertQuestion(shows expected: [String], in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let texts = questionTexts(in: app)
        for text in expected {
            XCTAssertTrue(texts.contains(text), "the question doesn't show \(text): \(texts)", file: file, line: line)
        }
    }

    @MainActor
    func waitForNoQuestion(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitFor({ !self.allow(in: app).exists }, timeout: 10), "the question is still open", file: file, line: line)
    }

    func assertStatus(_ status: String, of answer: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(answer["status"] as? String, status, "\(answer)", file: file, line: line)
    }

    // MARK: - Where things are

    /// The Session, Pane and Tab in front, which nothing a program asks for may change.
    struct Front: Equatable {
        let session: UUID?
        let pane: UUID?
        let tab: UUID?
    }

    func front() throws -> Front {
        let topology = try XCTUnwrap(BattyCLI.topology())
        let session = topology.selectedSession
        return Front(session: session?.id, pane: session?.focusedPaneID, tab: session.flatMap { $0.pane($0.focusedPaneID)?.activeTabID })
    }
}

extension XCTestCase {
    /// Kept also when the test passes.
    @MainActor
    func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "gallery.request.\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
