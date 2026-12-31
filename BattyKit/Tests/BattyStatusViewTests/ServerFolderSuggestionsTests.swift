// ServerFolderSuggestionsTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

nonisolated private func entry(_ name: String, _ kind: FileKind = .directory, target: FileKind? = nil) -> FileEntry {
    FileEntry(name: name, kind: kind, targetKind: target)
}

nonisolated private func listing(_ entries: [FileEntry], path: String = "/home/me", total: Int? = nil) -> FileListing {
    FileListing(resolved: path, entries: entries, totalCount: total ?? entries.count)
}

nonisolated private let protectedPaths = [
    "~/Documents/", "~/Documents/x", "/Users/x/Desktop/", "/Users/x/Desktop/p", "/Volumes/Disk/",
    "~/Library/Mobile Documents/", "~/Dev/../Downloads/",
]

nonisolated struct ServerFolderCompletionTests {
    @Test func queryListsTheParentOfTheTypedText() throws {
        let dev = try #require(ServerFolderCompletion.query(for: "~/Dev"))
        #expect(dev.listPath == "~")
        #expect(dev.stem == "Dev")
        #expect(dev.base == "~/")
        let ba = try #require(ServerFolderCompletion.query(for: "~/Developer/Ba"))
        #expect(ba.listPath == "~/Developer")
        #expect(ba.stem == "Ba")
        let me = try #require(ServerFolderCompletion.query(for: "/Users/me/"))
        #expect(me.listPath == "/Users/me")
        #expect(me.stem == "")
        let root = try #require(ServerFolderCompletion.query(for: "/u"))
        #expect(root.listPath == "/")
        #expect(root.base == "/")
    }

    @Test(arguments: ["Dev", "~", "", "foo/bar"])
    func noQueryForRelativeOrSlashlessText(text: String) {
        #expect(ServerFolderCompletion.query(for: text) == nil)
    }

    @Test func hiddenOnlyAfterALeadingDot() throws {
        let hidden = try #require(ServerFolderCompletion.query(for: "~/.co"))
        #expect(hidden.includeHidden)
        let plain = try #require(ServerFolderCompletion.query(for: "~/co"))
        #expect(!plain.includeHidden)
        let all = try #require(ServerFolderCompletion.query(for: "~/"))
        let result = ServerFolderCompletion.completions(from: listing([entry(".config"), entry("code")]), query: all, stem: "")
        #expect(result == ["~/code"])
    }

    @Test func completionsFilterByStemIgnoringCaseAndKeepTypedForm() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/dev"))
        let result = ServerFolderCompletion.completions(
            from: listing([entry("Desktop"), entry("Developer"), entry("devices")], path: "/Users/me"),
            query: query, stem: query.stem)
        #expect(result == ["~/Developer", "~/devices"])
    }

    @Test func onlyFoldersAndFolderSymlinksComplete() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/"))
        let result = ServerFolderCompletion.completions(
            from: listing([entry("a-file", .file), entry("b-dangling", .symlink), entry("c-filelink", .symlink, target: .file),
                           entry("d-dirlink", .symlink, target: .directory), entry("e-dir")]),
            query: query, stem: "")
        #expect(result == ["~/d-dirlink", "~/e-dir"])
    }

    @Test func cappedListingIsMarkedIncomplete() {
        let entries = (0..<1_000).map { entry("d\($0)") }
        #expect(ServerFolderCompletion.isIncomplete(listing(entries, total: 1_500)))
        #expect(!ServerFolderCompletion.isIncomplete(listing(entries)))
    }

    @Test func mergeOrdersTerminalThenRecentThenCompletionsWithoutDuplicates() {
        let merged = ServerFolderCompletion.merge(
            terminal: ["~/a", "~/t"], recent: ["~/a/", "~/r", "~/typed"], completions: ["~/a", "~/c"],
            typed: "~/typed", edited: false)
        #expect(merged == [
            ServerFolderSuggestion(text: "~/a", source: .terminal),
            ServerFolderSuggestion(text: "~/t", source: .terminal),
            ServerFolderSuggestion(text: "~/r", source: .recent),
            ServerFolderSuggestion(text: "~/c", source: .completion),
        ])

        let many = ServerFolderCompletion.merge(
            terminal: (0..<9).map { "/t\($0)" }, recent: (0..<9).map { "/r\($0)" },
            completions: (0..<20).map { "/c\($0)" }, typed: "", edited: false)
        #expect(many.filter { $0.source == .terminal }.count == 5)
        #expect(many.filter { $0.source == .recent }.count == 5)
        #expect(many.filter { $0.source == .completion }.count == 12)
    }

    @Test func unchangedPrefillShowsTerminalAndRecentUnfiltered() {
        let merged = ServerFolderCompletion.merge(terminal: ["/srv/x"], recent: ["~/y"], completions: [],
                                                  typed: "~/Developer/Batty", edited: false)
        #expect(merged.map(\.text) == ["/srv/x", "~/y"])
    }

    @Test func editedTextFiltersTerminalAndRecentByPrefix() {
        let merged = ServerFolderCompletion.merge(terminal: ["/srv/x", "~/Dev/t"], recent: ["~/y", "~/dev/r"],
                                                  completions: ["~/Dev/c"], typed: "~/Dev", edited: true)
        #expect(merged.map(\.text) == ["~/Dev/t", "~/dev/r", "~/Dev/c"])
    }

    @Test(arguments: protectedPaths)
    func protectedPathsMakeNoQuery(path: String) {
        #expect(ServerFolderCompletion.query(for: path) == nil)
    }

    @Test func protectedTypedTextMakesNoQueryEvenWhenItsFolderIsFine() {
        #expect(!ProtectedServerPath.mayPrompt("~"))
        #expect(ServerFolderCompletion.query(for: "~/Documents") == nil)
        #expect(ServerFolderCompletion.query(for: "/Users/x/Desktop") == nil)
    }

    @Test(arguments: ["~/docs/x", "~//docs/x", "~/./docs/x", "~/src/../docs/x", "~/docs//inner/x", "~/docs/./inner/x"])
    func noQueryThroughASymlinkHoweverItIsSpelled(text: String) {
        #expect(ServerFolderCompletion.query(for: text, symlinks: ["~/docs"]) == nil)
    }

    @Test(arguments: ["~/docs/../x", "~/docs/../", "~/docs/./../", "~/./docs/./../src/x", "~/docs/inner/../../x",
                      "~/docs/.", "/opt/link/../x", "/opt//link/./x", "/opt/link/.", "~/../me/docs/x"])
    func noQueryThroughAKnownSymlinkWithDotsOrAboveHome(text: String) {
        #expect(ServerFolderCompletion.query(for: text, symlinks: ["~/docs", "/opt/link"]) == nil)
    }

    @Test(arguments: ["~/src/../x", "~/src/..", "~/src/../", "/usr/../", "/usr/local/..", "/../x", "~/../x", "~/a/b/../c/"])
    func noQueryForAnyParentComponent(text: String) {
        #expect(ServerFolderCompletion.query(for: text) == nil)
    }

    @Test(arguments: ["~/docs/a/b", "~/docs/a/b/c/", "~/./docs//a/b/"])
    func noQueryUnderADeepSymlinkAncestor(text: String) {
        #expect(ServerFolderCompletion.query(for: text, symlinks: ["~/docs"]) == nil)
    }

    @Test(arguments: ["~/documents/", "~/DESKTOP/x", "/users/x/Downloads/", "/VOLUMES/Disk/", "~/Library/mobile documents/", "~/documents"])
    func caseVariantsOfProtectedFoldersMakeNoQuery(path: String) {
        #expect(ServerFolderCompletion.query(for: path) == nil)
    }

    @Test(arguments: ["~/Docs/x", "~/DOCS/", "~/./Docs//x", "~/Docs/a/b/"])
    func noQueryThroughACaseVariantOfAKnownSymlink(path: String) {
        #expect(ServerFolderCompletion.query(for: path, symlinks: ["~/docs"]) == nil)
    }

    @Test func aLookAlikeOfAKnownSymlinkStillLists() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/docsx/", symlinks: ["~/docs"]))
        #expect(query.listPath == "~/docsx")
    }

    @Test func aSiblingOfAKnownSymlinkStillLists() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/docsx/a/b", symlinks: ["~/docs"]))
        #expect(query.listPath == "~/docsx/a")
    }

    @Test func prefixesRunFromTheRootToThePath() {
        #expect(ServerFolderCompletion.prefixes(of: "~/a/b") == ["~", "~/a", "~/a/b"])
        #expect(ServerFolderCompletion.prefixes(of: "~") == ["~"])
        #expect(ServerFolderCompletion.prefixes(of: "/a/b") == ["/a", "/a/b"])
    }

    @Test func symlinksFromARespelledListingAreKeptResolved() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/./src//"))
        let links = ServerFolderCompletion.symlinks(in: listing([entry("link", .symlink, target: .directory)]), query: query)
        #expect(links == ["~/src/link"])
        #expect(ServerFolderCompletion.query(for: "~/src/link/x", symlinks: Set(links)) == nil)
        #expect(ServerFolderCompletion.query(for: "~/src/linked/x", symlinks: Set(links)) != nil)
    }

    @Test func aPrefixOfAProtectedFolderListsItsParent() throws {
        let query = try #require(ServerFolderCompletion.query(for: "~/Doc"))
        #expect(query.listPath == "~")
        #expect(ServerFolderCompletion.completions(from: listing([entry("Documents")]), query: query, stem: "Doc") == ["~/Documents"])
    }
}

@MainActor
struct ServerFolderSuggestionsTests {
    private let server = RemoteDataFixtures.server
    private let filesOpened = RemoteDataEvent.opened(DataOpened(service: "files", version: 1))

    private func makeModel(text: String = "", terminal: [String] = ["/home/me/t"], recent: [String] = ["~/r"],
                           gateOpen: Bool = true) -> (ServerFolderSuggestions, FakeRemoteData, TestClock) {
        let data = FakeRemoteData(gateOpen: gateOpen)
        let clock = TestClock()
        let model = ServerFolderSuggestions(server: server, initialText: text, terminalFolders: terminal,
                                            recentFolders: recent, data: data, clock: clock)
        return (model, data, clock)
    }

    /// Runs the debounce the last call started.
    private func settle(_ model: ServerFolderSuggestions, _ clock: TestClock) async {
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: ServerFolderSuggestions.debounce)
        await model.debounceTaskForTesting?.value
    }

    private func focus(_ model: ServerFolderSuggestions, _ clock: TestClock) async {
        model.setFieldFocused(true)
        await settle(model, clock)
    }

    private func type(_ text: String, _ model: ServerFolderSuggestions, _ clock: TestClock) async {
        model.textChanged(text)
        await settle(model, clock)
    }

    /// Opens the files subscription the model made; its requests answer with `respond`.
    @discardableResult
    private func openFiles(_ data: FakeRemoteData, holds: Bool = false,
                           respond: ((DataRequest) throws(RemoteTerminalError) -> JSONValue)? = nil) throws -> FakeRemoteSubscription {
        let files = try #require(data.subscription(service: "files"))
        files.holdsRequests = holds
        files.respond = respond
        files.send(filesOpened)
        return files
    }

    private func answering(_ answer: FileListing) throws -> (DataRequest) throws(RemoteTerminalError) -> JSONValue {
        let json = try JSONValue(encoding: answer)
        return { _ in json }
    }

    private func params(_ request: DataRequest) throws -> FileListParams {
        try #require(request.params).decode(FileListParams.self)
    }

    private func completions(_ model: ServerFolderSuggestions, _ text: String) -> [String] {
        model.suggestions(for: text).items.filter { $0.source == .completion }.map(\.text)
    }

    private func textRows(_ model: ServerFolderSuggestions, _ text: String) -> [String] {
        model.suggestions(for: text).items.filter { $0.source != .completion }.map(\.text)
    }

    @Test func nothingIsSentBeforeTheFieldHasFocus() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        model.textChanged("~/Dev")
        #expect(clock.pendingCount == 0)
        #expect(data.subscribes.isEmpty)

        await focus(model, clock)
        #expect(data.subscribes(service: "files").count == 1)
        #expect(data.subscribes.first?.open == RemoteGitStatusSource.filesOpen)
        let files = try openFiles(data, respond: try answering(listing([entry("Developer")])))
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)
        #expect(files.requests.first?.name == FilesService.Request.list)
    }

    @Test func listRequestAsksForFoldersAndNeverTouches() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/Dev", model, clock)
        let files = try openFiles(data, respond: try answering(listing([])))
        await model.requestTaskForTesting?.value
        let request = try #require(files.requests.first)
        #expect(request.name == "list")
        #expect(try params(request) == FileListParams(path: "~", directoriesOnly: true, includeHidden: nil, touch: nil))
        guard case .object(let object) = try #require(request.params) else {
            Issue.record("params aren't an object")
            return
        }
        #expect(object["touch"] == nil)
        #expect(object["includeHidden"] == nil)

        await type("~/.c", model, clock)
        await model.requestTaskForTesting?.value
        let hidden = try #require(files.requests.last)
        #expect(files.requests.count == 2)
        #expect(try params(hidden).includeHidden == true)
        #expect(try params(hidden).touch == nil)
        guard case .object(let hiddenObject) = try #require(hidden.params) else { return }
        #expect(hiddenObject["touch"] == nil)
    }

    @Test(arguments: protectedPaths)
    func noListIsSentForProtectedFolders(path: String) async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type(path, model, clock)
        #expect(data.subscribes.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.suggestions(for: "").items.map(\.text) == ["/home/me/t", "~/r"])
    }

    @Test(arguments: ["~/documents/", "~/DESKTOP/x"])
    func noListIsSentForCaseVariantsOfProtectedFolders(path: String) async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type(path, model, clock)
        #expect(data.subscribes.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.suggestions(for: "").items.map(\.text) == ["/home/me/t", "~/r"])
    }

    @Test func protectedTypedTextSendsNoListOfItsFolder() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/Documents", model, clock)
        #expect(data.subscribes.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.pendingListPathForTesting == nil)
    }

    @Test func aBurstOfTypingSendsOneRequest() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        model.textChanged("~/D")
        model.textChanged("~/De")
        await type("~/Dev", model, clock)
        #expect(clock.pendingCount == 0)
        let files = try openFiles(data, respond: try answering(listing([])))
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)
        #expect(try params(try #require(files.requests.first)).path == "~")
    }

    @Test func typingInTheSameFolderReusesTheListing() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/Dev", model, clock)
        let files = try openFiles(data, respond: try answering(listing([entry("Desktop"), entry("Developer"), entry("Devices")])))
        await model.requestTaskForTesting?.value
        #expect(completions(model, "~/Dev") == ["~/Developer", "~/Devices"])

        await type("~/Deve", model, clock)
        #expect(files.requests.count == 1)
        #expect(completions(model, "~/Deve") == ["~/Developer"])
    }

    @Test func atMostOneListInFlight() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/a/x", model, clock)
        let files = try openFiles(data, holds: true)
        #expect(await files.waitForHeldRequests(1))

        await type("~/b/y", model, clock)
        #expect(files.heldRequestCount == 1)
        #expect(model.pendingListPathForTesting == "~/b")
        await type("~/c/z", model, clock)
        #expect(files.heldRequestCount == 1)
        #expect(model.pendingListPathForTesting == "~/c")

        let first = try #require(model.requestTaskForTesting)
        files.answerHeld(at: 0, with: .success(try JSONValue(encoding: listing([]))))
        await first.value
        #expect(await files.waitForHeldRequests(2))
        #expect(files.heldRequestCount == 2)
        #expect(try params(files.requests[1]).path == "~/c")
        #expect(model.sentListRequestCount == 2)
        #expect(model.pendingListPathForTesting == nil)
    }

    @Test func aStaleAnswerIsNotShown() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/a/", model, clock)
        let files = try openFiles(data, holds: true)
        #expect(await files.waitForHeldRequests(1))
        await type("~/b/", model, clock)

        let first = try #require(model.requestTaskForTesting)
        files.answerHeld(at: 0, with: .success(try JSONValue(encoding: listing([entry("inside-a")]))))
        await first.value
        #expect(completions(model, "~/b/").isEmpty)
        #expect(model.answer == nil)

        #expect(await files.waitForHeldRequests(2))
        let second = try #require(model.requestTaskForTesting)
        files.answerHeld(at: 1, with: .success(try JSONValue(encoding: listing([]))))
        await second.value
        await type("~/a/", model, clock)
        #expect(files.requests.count == 2)
        #expect(completions(model, "~/a/") == ["~/a/inside-a"])
    }

    @Test(arguments: [RemoteErrorKind.timedOut, .notPermitted, .folderMissing, .gone, .serverError, .rateLimited, .cancelled])
    func failuresShowNoCompletionsAndKeepOtherSources(kind: RemoteErrorKind) async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        let files = try openFiles(data) { _ throws(RemoteTerminalError) -> JSONValue in
            throw RemoteDataFixtures.error(kind)
        }
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)
        let list = model.suggestions(for: "~/")
        #expect(list.items.filter { $0.source == .completion }.isEmpty)
        #expect(textRows(model, "~/") == ["~/r"])
        #expect(list.note == nil)
        #expect(model.suggestions(for: "").items.map(\.text) == ["/home/me/t", "~/r"])

        await type("~/x", model, clock)
        #expect(files.requests.count == 1)
    }

    @Test func failuresKeepTheTextSourcesForTheTypedPrefix() async throws {
        let (model, data, clock) = makeModel(terminal: ["~/t"], recent: ["~/r"])
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        try openFiles(data) { _ throws(RemoteTerminalError) -> JSONValue in
            throw RemoteDataFixtures.error(.timedOut)
        }
        await model.requestTaskForTesting?.value
        #expect(model.suggestions(for: "~/").items == [
            ServerFolderSuggestion(text: "~/t", source: .terminal),
            ServerFolderSuggestion(text: "~/r", source: .recent),
        ])
    }

    @Test func aCappedAnswerShowsTheNote() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/big/", model, clock)
        let entries = (0..<1_000).map { entry(String(format: "d%04d", $0)) }
        try openFiles(data) { request throws(RemoteTerminalError) -> JSONValue in
            let path = (try? request.params?.decode(FileListParams.self))?.path
            let answer = path == "~/big" ? listing(entries, total: 1_500) : listing([entry("big")])
            return (try? JSONValue(encoding: answer)) ?? .null
        }
        await model.requestTaskForTesting?.value
        let capped = model.suggestions(for: "~/big/")
        #expect(capped.items.filter { $0.source == .completion }.count == 12)
        #expect(capped.note?.contains("cameron") == true)

        await type("~/b", model, clock)
        await model.requestTaskForTesting?.value
        #expect(model.suggestions(for: "~/b").note == nil)
        #expect(completions(model, "~/b") == ["~/big"])
    }

    @Test func closedGateSubscribesNothingAndKeepsTextSources() async {
        let (model, data, clock) = makeModel(gateOpen: false)
        defer { model.close() }
        await focus(model, clock)
        await type("~/Dev", model, clock)
        await type("/srv/", model, clock)
        #expect(data.subscribes.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.suggestions(for: "").items.map(\.text) == ["/home/me/t", "~/r"])
    }

    @Test func endedFilesSubscriptionStopsCompletions() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/Dev", model, clock)
        let files = try openFiles(data, respond: try answering(listing([])))
        await model.requestTaskForTesting?.value
        files.send(.ended(RemoteDataFixtures.error(.gone)))

        await type("/srv/", model, clock)
        await type("/opt/x", model, clock)
        #expect(data.subscribes.count == 1)
        #expect(files.requests.count == 1)
        #expect(model.sentListRequestCount == 1)
    }

    @Test func neverListsThroughASymlinkItSaw() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        let files = try openFiles(data, respond: try answering(listing([entry("docs", .symlink, target: .directory), entry("src")])))
        await model.requestTaskForTesting?.value
        #expect(completions(model, "~/") == ["~/docs", "~/src"])

        await type("~/docs/", model, clock)
        await type("~/docs/inner/", model, clock)
        #expect(files.requests.count == 1)
        await type("~/src/", model, clock)
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 2)
    }

    @Test func neverListsThroughACaseVariantOfASymlinkItSaw() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        let files = try openFiles(data, respond: try answering(listing([entry("docs", .symlink, target: .directory), entry("src")])))
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)

        await type("~/Docs/", model, clock)
        #expect(files.requests.count == 1)
        #expect(model.sentListRequestCount == 1)
    }

    @Test(arguments: ["~//docs/x", "~/./docs/x", "~/src/../docs/x"])
    func neverListsThroughASymlinkSpelledAnotherWay(text: String) async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        let files = try openFiles(data, respond: try answering(listing([entry("docs", .symlink, target: .directory), entry("src")])))
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)

        await type(text, model, clock)
        #expect(files.requests.count == 1)
        #expect(model.sentListRequestCount == 1)
    }

    @Test(arguments: ["~/docs/../", "~/docs/../x", "~/docs/a/b/"])
    func neverListsPastASymlinkWithDotsOrDeeper(text: String) async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/", model, clock)
        let files = try openFiles(data, respond: try answering(listing([entry("docs", .symlink, target: .directory), entry("src")])))
        await model.requestTaskForTesting?.value
        #expect(files.requests.count == 1)

        await type(text, model, clock)
        #expect(files.requests.count == 1)
        #expect(model.sentListRequestCount == 1)
    }

    @Test func aParentComponentSendsNoList() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/src/../", model, clock)
        #expect(data.subscribes.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.pendingListPathForTesting == nil)
    }

    @Test func aPendingListIsDroppedWhenTheAnswerBeforeItShowsASymlink() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/proj/", model, clock)
        let files = try openFiles(data, holds: true)
        #expect(await files.waitForHeldRequests(1))
        await type("~/proj/link/", model, clock)
        #expect(model.pendingListPathForTesting == "~/proj/link")

        let first = try #require(model.requestTaskForTesting)
        files.answerHeld(at: 0, with: .success(try JSONValue(encoding: listing([entry("link", .symlink, target: .directory)]))))
        await first.value
        #expect(model.sentListRequestCount == 1)
        #expect(files.heldRequestCount == 1)
        #expect(files.requests.count == 1)
        #expect(model.pendingListPathForTesting == nil)
    }

    @Test func aPendingListWaitingForTheSubscriptionIsBuiltAgainWhenItOpens() async throws {
        let (model, data, clock) = makeModel()
        defer { model.close() }
        await focus(model, clock)
        await type("~/a/", model, clock)
        #expect(model.pendingListPathForTesting == "~/a")

        model.textChanged("~/Documents")
        let files = try openFiles(data, respond: try answering(listing([])))
        #expect(files.requests.isEmpty)
        #expect(model.sentListRequestCount == 0)
        #expect(model.pendingListPathForTesting == nil)
    }

    @Test func closeCancelsAndDeliversNothing() async throws {
        let (model, data, clock) = makeModel()
        await focus(model, clock)
        await type("~/a/", model, clock)
        let files = try openFiles(data, holds: true)
        #expect(await files.waitForHeldRequests(1))
        let request = try #require(model.requestTaskForTesting)
        model.textChanged("~/b/")
        #expect(await clock.waitForSleepers(1))

        model.close()
        model.close()
        #expect(files.cancelCount == 1)
        #expect(model.debounceTaskForTesting?.isCancelled == true)
        files.answerHeld(at: 0, with: .success(try JSONValue(encoding: listing([entry("x")]))))
        await request.value
        #expect(model.answer == nil)
        #expect(completions(model, "~/a/").isEmpty)
    }

    @Test func terminalFoldersComeFromRemoteTabsOnThatServer() throws {
        let other = RemoteServerRef(pin: "ffee0011", name: "gordon")
        let local = TabRuntime(workingDirectory: "/Users/test/local", hostBridgeFactory: .disabled)
        let pane = PaneRuntime(tabs: [local])
        let reported = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())))
        reported.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller),
                                                      metadata: TerminalMetadata(workingDirectory: "/home/me/a")))
        let elsewhere = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: other, request: .attach(terminalID: "t2", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())))
        elsewhere.remote?.apply(RemoteTerminalSnapshot(terminalID: "t2", connection: .live(.controller),
                                                       metadata: TerminalMetadata(workingDirectory: "/other")))
        _ = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: server, request: .create(workingDirectory: "~/b", command: nil, labels: [:]), channel: FakeRemoteChannel(),
            clock: TestClock())))

        #expect(ServerFolderSuggestions.terminalFolders(pin: server.pin, tabs: pane.tabs) == ["/home/me/a", "~/b"])
    }
}

nonisolated struct ServerFolderMemoryTests {
    private let bag = TestDefaultsBag()

    @Test func recordKeepsNewestFirstPerServerWithoutDuplicates() {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: "p1", folder: "~/a", defaults: defaults)
        ServerFolderMemory.record(pin: "p1", folder: "~/b", defaults: defaults)
        ServerFolderMemory.record(pin: "p2", folder: "/srv/x", defaults: defaults)
        #expect(ServerFolderMemory.recentFolders(forPin: "p1", defaults: defaults) == ["~/b", "~/a"])
        ServerFolderMemory.record(pin: "p1", folder: "~/a/", defaults: defaults)
        #expect(ServerFolderMemory.recentFolders(forPin: "p1", defaults: defaults) == ["~/a/", "~/b"])
        #expect(ServerFolderMemory.recentFolders(forPin: "p2", defaults: defaults) == ["/srv/x"])
        #expect(ServerFolderMemory.recentFolders(forPin: "p3", defaults: defaults).isEmpty)
    }

    @Test func recordCapsAtTen() {
        let defaults = bag.make()
        for index in 0..<14 {
            ServerFolderMemory.record(pin: "p", folder: "/f\(index)", defaults: defaults)
        }
        let folders = ServerFolderMemory.recentFolders(forPin: "p", defaults: defaults)
        #expect(folders.count == 10)
        #expect(folders.first == "/f13")
        #expect(folders.last == "/f4")
    }

    @Test func recordingTheFrontFolderAgainChangesNothing() throws {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: "p", folder: "~/old", defaults: defaults)
        ServerFolderMemory.record(pin: "p", folder: "~/new", defaults: defaults)
        let before = try #require(defaults.dictionary(forKey: ServerFolderMemory.recentFoldersByServerKey) as? [String: [String]])
        ServerFolderMemory.record(pin: "p", folder: "~/new", defaults: defaults)
        ServerFolderMemory.record(pin: "p", folder: "  ", defaults: defaults)
        let after = defaults.dictionary(forKey: ServerFolderMemory.recentFoldersByServerKey) as? [String: [String]]
        #expect(after == before)
        #expect(before["p"] == ["~/new", "~/old"])
    }

    @Test func recordingTheFrontFolderAgainWritesNothing() {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: "p", folder: "~/old", defaults: defaults)
        ServerFolderMemory.record(pin: "p", folder: "~/new", defaults: defaults)
        let writes = DefaultsWriteCounter(defaults)
        defer { writes.stop() }
        ServerFolderMemory.record(pin: "p", folder: "~/new", defaults: defaults)
        ServerFolderMemory.record(pin: "p", folder: "  ", defaults: defaults)
        #expect(writes.count == 0)
        ServerFolderMemory.record(pin: "p", folder: "~/old", defaults: defaults)
        #expect(writes.count == 1)
    }

    @Test func foldersAreStoredAsTyped() {
        let defaults = bag.make()
        ServerFolderMemory.record(pin: "p", folder: "~/x", defaults: defaults)
        ServerFolderMemory.record(pin: "p", folder: "/private/../tmp/y", defaults: defaults)
        #expect(ServerFolderMemory.recentFolders(forPin: "p", defaults: defaults) == ["/private/../tmp/y", "~/x"])
    }
}

/// Counts `UserDefaults.didChangeNotification` posts for one defaults object,
/// which `set(_:forKey:)` posts synchronously even when the value is equal.
nonisolated private final class DefaultsWriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private var token: (any NSObjectProtocol)?

    init(_ defaults: UserDefaults) {
        token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                       queue: nil) { [weak self] _ in
            guard let self else { return }
            lock.withLock { writes += 1 }
        }
    }

    var count: Int { lock.withLock { writes } }

    func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}
