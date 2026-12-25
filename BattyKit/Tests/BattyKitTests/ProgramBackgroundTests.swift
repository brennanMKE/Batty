// ProgramBackgroundTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

/// `background.apply` and `background.list` from a program in a remote terminal. A request itself
/// must fetch nothing and must not tell which pictures are downloaded; only Allow may download.
@MainActor
struct ProgramBackgroundTests {
    typealias Row = RemoteRequestQuestion.Row

    private let world: ProjectBackgroundFixture
    private let f = ProgramChangeFixture()
    private let tab: TabRuntime
    private let beside: TabRuntime
    private let mine: SessionRuntime
    private let other: SessionRuntime
    private let store: AppStateStore
    private var hosted: HostedBackgroundsModel { store.backgroundImages.hosted }

    init() throws {
        world = try ProjectBackgroundFixture()
        tab = f.remoteTab(title: "zsh")
        beside = f.remoteTab(title: "logs")
        mine = f.session([tab, beside])
        other = world.session()
        store = world.appStore(sessions: [other, mine])
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        store.windows[0].selectedSessionID = other.id
    }

    private func loadCatalog(downloading titles: [String] = ["Blue Waves", "Harbor"], described: Bool = false) async throws {
        try await world.loadBuiltInPictures(into: hosted, downloading: titles, described: described)
    }

    private static func picture(_ set: String, _ title: String, _ more: [String: ChannelJSON] = [:]) -> [String: ChannelJSON] {
        more.merging(["background-set": .string(set), "background-image": .string(title)]) { $1 }
    }

    /// Allows the question and waits for the answer that ends the copying.
    private func allowAndWait() async throws -> ChannelAnswer {
        let count = f.answers.count
        let answer = try await f.answer(after: { try f.allow(tab) })
        #expect(f.answers.count == count + 1)
        return answer
    }

    private static let redURL = URL(string: "https://batty.sstools.co/backgrounds/red.png")!
    private static let red = picture("Abstract", "Red Waves")
    private static let downloadNote = "Batty doesn't have this background image on this Mac yet. If you click Allow, it downloads the image from batty.sstools.co and then sets it."

    /// As after a relaunch, with automatic checks off.
    private func relaunch() {
        store.backgroundImages = world.newBackgroundImages(for: store)
        #expect(hosted.catalogs.isEmpty)
    }

    /// The last answer's bytes without the id of its request.
    private func lastBytes() throws -> String {
        let text = String(decoding: try #require(f.bytes.last), as: UTF8.self)
        let id = try #require(f.answers.last?.id).uuidString
        #expect(text.contains(id))
        return text.replacingOccurrences(of: id, with: "")
    }

    private func decline() throws {
        let offers = try f.offers(tab)
        offers.decline(try #require(offers.offer).id)
    }

    /// Removes the full copy of a picture, as if it had never been downloaded.
    private func removeCopy(of title: String) throws {
        let digest = try #require(hosted.builtInImagesOnThisMac().first { $0.image.title == title }).digest
        try FileManager.default.removeItem(at: world.hostedFolder.appendingPathComponent(digest))
    }

    /// A catalog the user added: one set of its own, and one with the name of a built-in set.
    private func addCatalog() async throws {
        let added = URL(string: "https://catalogs.example.com/catalog.json")!
        func set(_ name: String, _ title: String, _ id: String) throws -> [String: Any] {
            world.catalogFetcher.set(.ok(try BackgroundTestImage.encoded(width: 90)), for: URL(string: "https://catalogs.example.com/\(id).png")!)
            return ["name": name, "images": [["title": title, "full": "\(id).png", "thumbnail": "\(id)-thumb.png"]]]
        }
        let sets = [try set("Private", "Plan", "plan"), try set("Abstract", "Secret", "secret")]
        world.catalogFetcher.set(.ok(CatalogJSON.data(["sets": sets])), for: added)
        #expect(await hosted.addCatalog(added.absoluteString) == .success(added))
        for image in try #require(hosted.catalogs.last?.catalog).allImages { try #require(await hosted.select(image).value != nil) }
    }

    private func addOwnPicture() async throws -> String {
        _ = try await world.copy(in: world.appWideFolder, width: 300, named: "HIDDEN-PHOTO.png")
        await store.backgroundImages.refresh()
        return try #require(store.backgroundImages.entries.first).name
    }

    // MARK: - The list

    private func list(_ set: String? = nil) throws -> ChannelBackgroundList {
        let answer = try f.answer(.backgroundList, set.map { ["set": .string($0)] } ?? [:], from: tab, to: store)
        #expect(answer.status == .ok)
        return try #require(answer.result(as: ChannelBackgroundList.self))
    }

    @Test func everyBuiltInPictureIsListed() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        let abstract = [ChannelBackgroundList.Image(set: "Abstract", title: "Blue Waves"), .init(set: "Abstract", title: "Red Waves")]
        #expect(try list() == ChannelBackgroundList(
            images: abstract + [.init(set: "Sea", title: "Harbor"), .init(set: "Deep Space", title: "Orbit at Sunrise")]))
        #expect(try list("abstract") == ChannelBackgroundList(images: abstract))
        #expect(try list("No Such Set") == ChannelBackgroundList(images: []))
        #expect(world.catalogFetcher.requests.count == fetches)
    }

    @Test func theListIsTheSameWhateverIsDownloaded() async throws {
        var seen: [[String]] = []
        for titles in [[], ["Red Waves", "Harbor"], ["Blue Waves", "Red Waves", "Harbor", "Orbit at Sunrise"]] {
            try await loadCatalog(downloading: titles, described: true)
            #expect(Set(hosted.builtInImagesOnThisMac().map(\.image.title)) == Set(titles))
            let fetches = world.catalogFetcher.requests.count
            seen.append(try [nil, "Abstract", "Sea"].map { set in
                #expect(try !list(set).images.isEmpty)
                return try lastBytes()
            })
            #expect(world.catalogFetcher.requests.count == fetches)
        }
        #expect(seen[0] == seen[1] && seen[1] == seen[2])
    }

    @Test func aCatalogOnDiskIsListedAfterARelaunch() async throws {
        try await loadCatalog(downloading: [])
        let before = try list()
        let fetches = world.catalogFetcher.requests.count
        relaunch()
        #expect(try list() == before && before.images.count == 4)
        #expect(world.catalogFetcher.requests.count == fetches)
    }

    /// Every name gets one answer, whether or not a catalog is on disk or shown in Settings.
    @Test func aUserWhoNeverOpenedBackgroundSetsCausesNoRequest() async throws {
        try await addCatalog()
        let own = try await addOwnPicture()
        let fetches = world.catalogFetcher.requests.count
        var lists: Set<String> = [], refusals: Set<String> = []
        for isOnDisk in [false, true] {
            if isOnDisk {
                let sets = [["name": "Abstract", "images": [["title": "Blue Waves", "full": "blue.png", "thumbnail": "blue-thumb.png"]]]]
                await hosted.cache.store(body: CatalogJSON.data(["sets": sets]), validators: HostedValidators(), for: BackgroundCatalog.builtInURL, at: world.clock.now)
                #expect(hosted.cache.readCatalog(for: BackgroundCatalog.builtInURL) != nil)
                _ = try list()
                #expect(hosted.catalogs.filter(\.isBuiltIn).isEmpty)
                await hosted.loadCatalogRows()
                #expect(hosted.catalogs.first?.catalog != nil && hosted.catalogs.first?.isBuiltIn == true)
            }
            for (set, title) in [("Abstract", "Blue Waves"), ("Abstract", "Secret"), ("Private", "Plan"), (AppStateStore.myImagesSetName, own), ("No Such Set", "Nothing")] {
                for named in [nil, set] {
                    #expect(try list(named) == ChannelBackgroundList(images: [], note: ChannelBackgroundList.notLoadedNote))
                    lists.insert(try lastBytes())
                }
                let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
                #expect(answer.status == .failed && answer.message == ChannelBackgroundList.notLoadedNote && answer.field == nil)
                refusals.insert(try lastBytes())
            }
        }
        #expect(lists.count == 1 && refusals.count == 1)
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(!hosted.hasBrowsed && mine.backgroundOverride == nil)
    }

    @Test func descriptionsComeOnlyWithASet() async throws {
        try await loadCatalog(described: true)
        #expect(try list() == ChannelBackgroundList(
            images: [.init(set: "Abstract", title: "Blue Waves"), .init(set: "Abstract", title: "Red Waves"),
                     .init(set: "Sea", title: "Harbor"), .init(set: "Deep Space", title: "Orbit at Sunrise")],
            note: ChannelBackgroundList.nameASetNote))
        #expect(try list("abstract") == ChannelBackgroundList(
            images: [.init(set: "Abstract", title: "Blue Waves", description: "About Blue Waves"),
                     .init(set: "Abstract", title: "Red Waves", description: "About Red Waves")], note: BackgroundListReply.authorsNote))
        #expect(try list("No Such Set") == ChannelBackgroundList(images: []))
    }

    /// The largest set Batty's own catalog has today, in the answer a server gets.
    @Test func everyBuiltInSetFitsWithItsDescriptions() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repo.appendingPathComponent("website/backgrounds/catalog.json"))
        let sets = try BackgroundCatalogParser.parse(data, catalogURL: BackgroundCatalog.builtInURL).sets
        #expect(!sets.isEmpty)
        for set in sets {
            let list = ChannelBackgroundList(
                images: set.images.map { .init(set: set.name, title: $0.title, description: $0.description) }, note: BackgroundListReply.authorsNote)
            #expect(list.fitted() == list, "\(set.name)")
        }
        let titles = ChannelBackgroundList(
            images: sets.flatMap { set in set.images.map { .init(set: set.name, title: $0.title) } }, note: ChannelBackgroundList.nameASetNote)
        #expect(titles.fitted() == titles)
    }

    @Test func aListCutWithDescriptionsKeepsItsNoteAndFits() throws {
        let long = String(repeating: "\u{1F600}", count: BackgroundCatalogLimits.descriptionLength)
        let images = (0..<100).map { ChannelBackgroundList.Image(set: "Set", title: "Title \($0)", description: long) }
        let cut = ChannelBackgroundList(images: images, note: BackgroundListReply.authorsNote).fitted()
        #expect(cut.note == BackgroundListReply.authorsNote)
        let omitted = try #require(cut.omitted)
        #expect(!cut.images.isEmpty && cut.images.count + omitted == 100)
        #expect(try ChannelAnswer(id: UUID(), status: .ok, result: try ChannelJSON(encoding: cut), app: "Batty/1.7.0", mac: "MacBook").encoded().count
            <= ChannelLimits.maxBytes)
    }

    @Test func theListHasNoPathURLOrDigest() async throws {
        try await loadCatalog()
        #expect(try !list().images.isEmpty)
        let result = try #require(f.answers.last?.result)
        let text = String(decoding: try ChannelJSON.compactData(result), as: UTF8.self)
        let digests = HostedImageStore.records(in: world.hostedFolder).map(\.digest)
        #expect(digests.count == 2)
        for marker in digests + ["/", "http", "png", "digest", "download"] {
            #expect(!text.contains(marker) && !ChannelBackgroundList.notLoadedNote.contains(marker), "\(marker)")
        }
    }

    @Test func aLongListIsCut() throws {
        let images = (0..<400).map { ChannelBackgroundList.Image(set: "Set \($0)", title: String(repeating: "\u{1F600}", count: 20)) }
        let cut = ChannelBackgroundList(images: images).fitted()
        #expect(cut.images == Array(images.prefix(cut.images.count)))
        #expect(cut.images.count > 50)
        #expect(cut.images.count + (try #require(cut.omitted)) == 400)
        #expect(try ChannelAnswer(id: UUID(), status: .ok, result: try ChannelJSON(encoding: cut), app: "Batty/1.7.0", mac: "MacBook").encoded().count
            <= ChannelLimits.maxBytes)
        #expect(ChannelBackgroundList(images: Array(images.prefix(3))).fitted() == ChannelBackgroundList(images: Array(images.prefix(3))))
    }

    @Test func myImagesAndAddedCatalogsLookUnknown() async throws {
        try await loadCatalog()
        try await addCatalog()
        let own = try await addOwnPicture()

        #expect(try list().images.map(\.set) == ["Abstract", "Abstract", "Sea", "Deep Space"])
        #expect(try list("Abstract").images.map(\.title) == ["Blue Waves", "Red Waves"])
        func refusals(_ names: [(String, String)], field: String) throws -> Set<String> {
            Set(try names.map { set, title in
                let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
                #expect(answer.status == .invalid && answer.field == field, "\(set), \(title)")
                return try lastBytes()
            })
        }
        let unknown = [("Private", "Plan"), (AppStateStore.myImagesSetName, own), ("No Such Set", "Nothing")]
        #expect(try refusals(unknown, field: "background-set").count == 1)
        #expect(try refusals([("Abstract", "Secret"), ("Abstract", own), ("Abstract", "Nothing")], field: "background-image").count == 1)
        let lists = try unknown.map { set, _ in
            #expect(try list(set).images.isEmpty)
            return try lastBytes()
        }
        #expect(Set(lists).count == 1)
        #expect(f.bytes.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("HIDDEN") })
    }

    @Test func anUnknownPictureIsInvalidAndNotFetched() async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        let fetches = world.catalogFetcher.requests.count
        for (set, title, field) in [("Abstract", "Nothing", "background-image"), ("Sea", "Nothing", "background-image"),
                                    ("Sea", "Red Waves", "background-image"), ("Nothing", "Harbor", "background-set")] {
            let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == field, "\(set), \(title)")
        }
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(mine.backgroundOverride == nil)
    }

    // MARK: - A picture that isn't on this Mac

    @Test func aPictureThatIsNotHereIsAskedAboutAndSaysSo() async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.picture("abstract", "red waves"), from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.rows == [.init(label: "Background", before: "", after: "Red Waves (Abstract)"),
                                  .init(label: "Image Opacity", before: "", after: "30%")])
        #expect(question.note == Self.downloadNote && question.action == .allow)
        #expect(f.answers.isEmpty && mine.backgroundOverride == nil)
        #expect(world.catalogFetcher.requests.count == fetches)
    }

    @Test func aDownloadedPictureHasNoNote() async throws {
        try await loadCatalog()
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.note == nil)
    }

    @Test(arguments: [false, true])
    func allowDownloadsOnlyThatPictureThenSetsIt(isRelaunched: Bool) async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        if isRelaunched { relaunch() }
        // A catalog check would be due.
        await world.clock.advance(by: .seconds(HostedBackgroundsModel.refreshInterval * 2))
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.red.merging(["opacity": .int(45)]) { $1 }, from: tab, to: store)
        #expect(world.catalogFetcher.requests.count == fetches)
        let answer = try await allowAndWait()
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches) == [Self.redURL])
        let path = try #require(mine.backgroundOverride?.imagePath)
        #expect(path.hasPrefix(world.paneFolder.path) && FileManager.default.fileExists(atPath: path))
        let served = try BackgroundTestImage.encoded(width: 65)
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == BackgroundTestImage.digest(of: served))
        #expect(mine.backgroundOverride?.imageOpacity == 0.45)
        #expect(other.backgroundOverride == nil && tab.backgroundOverride == nil)
        #expect(answer.status == .ok && answer.message == nil)
        #expect(answer.result == .object([
            "level": .string("session"), "id": .string(mine.id.uuidString), "changed": .bool(true), "followsNextLevel": .bool(false),
            "set": .string("Abstract"), "image": .string("Red Waves"), "imageOpacityPercent": .int(45),
        ]))
        #expect(try f.answer(.backgroundApply, Self.red, from: tab, to: store).result(as: ChannelBackgroundEdit.self)?.changed == false)
    }

    @Test func dontAllowDownloadsNothing() async throws {
        try await loadCatalog(downloading: [])
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.red, from: tab, to: store)
        try decline()
        #expect(f.answers.map(\.status) == [.declined])
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(hosted.fetches.isEmpty && mine.backgroundOverride == nil)
    }

    @Test func aFailedDownloadChangesNothingAndSaysSo() async throws {
        try await loadCatalog(downloading: [])
        world.catalogFetcher.set(.failure(.unreachable), for: Self.redURL)
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        try f.send(.backgroundApply, Self.red, from: tab, to: store)
        let answer = try await allowAndWait()
        #expect(answer.status == .failed && answer.message == AppStateStore.pictureNotSet && answer.result == nil)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(try f.offers(tab).isBusy == false)
    }

    /// Allows Red Waves and returns once its download has started; it is held until released.
    private func allowAndHoldTheDownload(_ more: [String: ChannelJSON] = [:]) async throws {
        world.catalogFetcher.hold(Self.redURL)
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.red.merging(more) { $1 }, from: tab, to: store)
        try f.allow(tab)
        #expect(await world.catalogFetcher.waitForRequests(fetches + 1))
        #expect(try f.offers(tab).isBusy && f.answers.isEmpty)
    }

    /// The next change of `session`'s background, as an event.
    private func nextBackground(of session: SessionRuntime) -> AsyncMailbox<Void> {
        let changes = AsyncMailbox<Void>()
        withObservationTracking { _ = session.backgroundOverride } onChange: { changes.put(()) }
        return changes
    }

    @Test func aChangeWhileDownloadingFailsAndKeepsTheUsersChoice() async throws {
        try await loadCatalog(downloading: [])
        try await allowAndHoldTheDownload()
        mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed && answer.message == nil)
        #expect(mine.backgroundOverride == secondBackgroundValue(path: nil))
    }

    /// The question names batty.sstools.co, so nothing else may be named or fetched.
    @Test func aPictureOnAnotherHostIsUnknown() async throws {
        try await loadCatalog(downloading: [])
        let sets = [["name": "Abstract", "images": [
            ["title": "Blue Waves", "full": "blue.png", "thumbnail": "blue-thumb.png"],
            ["title": "Elsewhere", "full": "https://images.example.com/x.png", "thumbnail": "x-thumb.png"],
        ]], ["name": "Away", "images": [["title": "Far", "full": "https://images.example.com/far.png", "thumbnail": "far-thumb.png"]]]]
        await hosted.cache.store(body: CatalogJSON.data(["sets": sets]), validators: HostedValidators(), for: BackgroundCatalog.builtInURL, at: world.clock.now)
        relaunch()
        let fetches = world.catalogFetcher.requests.count
        #expect(try list().images == [.init(set: "Abstract", title: "Blue Waves")])
        #expect(hosted.catalogs.first?.catalog?.allImages.count == 3)
        for (set, title, field) in [("Abstract", "Elsewhere", "background-image"), ("Away", "Far", "background-set")] {
            let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == field)
        }
        #expect(world.catalogFetcher.requests.count == fetches)
    }

    @Test func twoTabsAskingForOnePictureShareItsDownload() async throws {
        try await loadCatalog(downloading: [])
        let fetches = world.catalogFetcher.requests.count
        try await allowAndHoldTheDownload()
        try f.send(.backgroundApply, Self.red.merging(["tab": .string(beside.id.uuidString)]) { $1 }, from: beside, to: store)
        #expect(try f.question(beside)?.note == Self.downloadNote)
        try f.allow(beside)
        _ = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        if f.answers.count < 2 { _ = try await f.answer(after: {}) }
        #expect(f.answers.map(\.status) == [.ok, .ok])
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches) == [Self.redURL])
        #expect(mine.backgroundOverride?.imagePath != nil && mine.backgroundOverride?.imagePath == beside.backgroundOverride?.imagePath)
    }

    @Test func aCancelledDownloadChangesNothingAndSaysSo() async throws {
        try await loadCatalog(downloading: [])
        try await allowAndHoldTheDownload()
        let answer = try await f.answer(after: {
            hosted.cancelFetch(HostedImageKey(url: Self.redURL))
            world.catalogFetcher.release(Self.redURL)
        })
        #expect(answer.status == .failed && answer.message == AppStateStore.pictureNotSet)
        #expect(mine.backgroundOverride == nil)
    }

    @Test func theTargetClosingWhileDownloadingChangesNothingElse() async throws {
        try await loadCatalog(downloading: [])
        try await allowAndHoldTheDownload(["tab": .string(beside.id.uuidString)])
        store.windows[0].closeTab(id: beside.id)
        #expect(store.tabRuntime(id: beside.id) == nil)
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed)
        #expect(mine.backgroundOverride == nil && tab.backgroundOverride == nil && other.backgroundOverride == nil)
    }

    /// Asked of the change itself: closing the Session also closes the asking Tab.
    @Test func theSessionClosingWhileDownloadingChangesNothingElse() async throws {
        try await loadCatalog(downloading: [])
        world.catalogFetcher.hold(Self.redURL)
        let fetches = world.catalogFetcher.requests.count
        let location = try #require(store.windows[0].locate(tabID: tab.id))
        let apply = ChannelBackgroundApply(picture: .named(ChannelBackground(set: "Abstract", image: "Red Waves")),
                                           opacity: nil, terminalOpacity: nil, session: nil, tab: nil)
        guard case .change(let change) = store.prepareProgramChange(.backgroundApply(apply), at: location) else {
            Issue.record("not a change")
            return
        }
        let failed = AsyncMailbox<Bool>()
        change.perform { outcome in
            if case .failed = outcome { failed.put(true) } else { failed.put(false) }
        }
        #expect(await world.catalogFetcher.waitForRequests(fetches + 1))
        store.windows[0].removeSession(id: mine.id)
        world.catalogFetcher.release(Self.redURL)
        #expect(await failed.next() == true)
        #expect(mine.backgroundOverride == nil && other.backgroundOverride == nil)
    }

    @Test func theAskingTabClosingWhileDownloadingStillSetsThePicture() async throws {
        try await loadCatalog(downloading: [])
        try await allowAndHoldTheDownload()
        store.windows[0].closeTab(id: tab.id)
        #expect(store.tabRuntime(id: tab.id) == nil)
        let changes = nextBackground(of: mine)
        world.catalogFetcher.release(Self.redURL)
        #expect(await changes.next() != nil)
        #expect(mine.backgroundOverride?.imagePath != nil && f.answers.isEmpty)
    }

    @Test func aDownloadThatOutlastsTheAnswerStillSetsThePicture() async throws {
        try await loadCatalog(downloading: [])
        try await allowAndHoldTheDownload()
        try f.giveUp(on: tab, in: store)
        #expect(mine.backgroundOverride == nil)
        let changes = nextBackground(of: mine)
        world.catalogFetcher.release(Self.redURL)
        #expect(await changes.next() != nil)
        #expect(mine.backgroundOverride?.imagePath != nil)
        #expect(f.answers.isEmpty)
    }

    @Test func aCopyThatArrivesWhileAskingAsksAgain() async throws {
        try await loadCatalog(downloading: [])
        try f.send(.backgroundApply, Self.red, from: tab, to: store)
        let red = try #require(hosted.builtInImage(set: "Abstract", title: "Red Waves"))
        try #require(await hosted.select(red.image).value != nil)
        try f.allow(tab)
        #expect(f.answers.isEmpty && mine.backgroundOverride == nil)
        var question = try #require(try f.question(tab))
        #expect(question.note == nil)

        // And when it goes again.
        let fetches = world.catalogFetcher.requests.count
        try removeCopy(of: "Red Waves")
        try f.allow(tab)
        #expect(f.answers.isEmpty && mine.backgroundOverride == nil)
        question = try #require(try f.question(tab))
        #expect(question.note == Self.downloadNote)
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(try await allowAndWait().status == .ok)
    }

    @Test func aPictureWithoutACopyShowsWhatItReplaces() async throws {
        try await loadCatalog(downloading: [])
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        let name = store.pictureName(path: path)
        func background(_ args: [String: ChannelJSON]) throws -> Row? {
            try f.send(.backgroundApply, args, from: tab, to: store)
            defer { try? f.offers(tab).withdraw() }
            return try f.question(tab)?.rows.first { $0.label == "Background" }
        }
        let after = "Red Waves (Abstract)"
        #expect(try background(Self.red) == .init(label: "Background", before: "", after: after))
        mine.setBackgroundOverride(projectBackgroundValue(path: path))
        #expect(try background(Self.red) == .init(label: "Background", before: name, after: after))
        #expect(try background(Self.picture("Abstract", "Red Waves", ["tab": .string(tab.id.uuidString)]))
            == .init(label: "Background", before: "\(name) (automatic)", after: after))
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(try background(Self.red) == .init(label: "Background", before: "", after: after))
    }

    /// Batty compares pictures by the downloaded copy, so without it the same picture is asked about.
    @Test func aPictureInUseWhoseCopyIsGoneIsAskedAbout() async throws {
        try await loadCatalog()
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store)
        #expect(try await allowAndWait().status == .ok)
        let shown = mine.backgroundOverride
        try removeCopy(of: "Blue Waves")
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.note == Self.downloadNote)
        #expect(try await allowAndWait().status == .ok)
        #expect(mine.backgroundOverride == shown)
    }

    /// Whatever a program can hear before the user allows, for a downloaded picture and a missing one.
    @Test func noAnswerTellsWhatIsDownloaded() async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        func heard(_ title: String) async throws -> [String] {
            var heard: [String] = []
            let args = Self.picture("Abstract", title)
            let first = f.answers.count
            try f.send(.backgroundApply, args, from: tab, to: store)
            #expect(f.answers.count == first)
            try f.send(.backgroundApply, args, from: tab, to: store)
            heard.append(try lastBytes())
            try f.send(.backgroundList, ["set": .string("Abstract")], from: tab, to: store)
            heard.append(try lastBytes())
            try decline()
            heard.append(try lastBytes())
            heard.append(try { _ = try f.answer(.backgroundApply, Self.picture("Sea", title), from: tab, to: store); return try lastBytes() }())
            #expect(f.answers.dropFirst(first).map(\.status) == [.busy, .ok, .declined, .invalid])
            return heard
        }
        let downloaded = try await heard("Blue Waves")
        let missing = try await heard("Red Waves")
        #expect(downloaded == missing)
        #expect(mine.backgroundOverride == nil)
    }

    // MARK: - Applying

    @Test func aNewPictureShowsItsStartingOpacity() async throws {
        try await loadCatalog()
        try f.send(.backgroundApply, Self.picture("abstract", "blue waves"), from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to change this Session")
        #expect(question.sessionID == mine.id && question.tabID == nil && question.tabTitle == nil)
        #expect(question.rows == [.init(label: "Background", before: "", after: "Blue Waves (Abstract)"),
                                  .init(label: "Image Opacity", before: "", after: "30%")])
        #expect(mine.backgroundOverride == nil)
    }

    /// A background of its own is complete, so it also stops following the app-wide terminal opacity.
    @Test func aTerminalOpacityThatStopsFollowingIsShown() async throws {
        try await loadCatalog()
        SettingsPreference.writeBackground(appWideBackgroundValue(path: nil), defaults: world.testDefaults.defaults)
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store)
        #expect(try f.question(tab)?.rows.last == .init(label: "Terminal Opacity", before: "90% (automatic)", after: "100%"))
    }

    @Test func allowSetsTheCopy() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        let digest = try #require(HostedImageStore.records(in: world.hostedFolder).first { $0.url.absoluteString.hasSuffix("blue.png") }).digest
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves", ["terminal-opacity": .int(70)]), from: tab, to: store)
        #expect(mine.backgroundOverride == nil)
        let answer = try await allowAndWait()
        let value = try #require(mine.backgroundOverride)
        let path = try #require(value.imagePath)
        #expect(path.hasPrefix(world.paneFolder.path) && FileManager.default.fileExists(atPath: path))
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == digest)
        #expect(value.imageOpacity == 0.3 && value.terminalOpacity == 0.7)
        #expect(other.backgroundOverride == nil && tab.backgroundOverride == nil)
        #expect(store.windows[0].selectedSessionID == other.id)
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(answer.status == .ok)
        #expect(answer.result == .object([
            "level": .string("session"), "id": .string(mine.id.uuidString), "changed": .bool(true), "followsNextLevel": .bool(false),
            "set": .string("Abstract"), "image": .string("Blue Waves"), "terminalOpacityPercent": .int(70),
        ]))

        // The picture is there now, so only the rest is asked about, and the copy stays.
        #expect(try f.answer(.backgroundApply, Self.picture("Abstract", "Blue Waves", ["opacity": .int(30)]), from: tab, to: store)
            .result(as: ChannelBackgroundEdit.self)?.changed == false)
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves", ["opacity": .int(45)]), from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Image Opacity", before: "30%", after: "45%")])
        try f.allow(tab)
        #expect(mine.backgroundOverride == value.withImageOpacity(0.45))
    }

    @Test func anotherTabIsNamedInTheQuestion() async throws {
        try await loadCatalog()
        try f.send(.backgroundApply, Self.picture("Sea", "Harbor", ["tab": .string(tab.id.uuidString)]), from: tab, to: store)
        #expect(try f.question(tab)?.title == "A program on cameron wants to change this Tab's background")
        #expect(try f.question(tab)?.tabTitle == nil)
        try f.offers(tab).withdraw()

        try f.send(.backgroundApply, Self.picture("Sea", "Harbor", ["tab": .string(beside.id.uuidString)]), from: tab, to: store)
        let question = try #require(try f.question(tab))
        #expect(question.title == "A program on cameron wants to change the background of another Tab in this Session")
        #expect(question.tabTitle == "logs" && question.tabID == beside.id)
        let answer = try await allowAndWait()
        #expect(answer.status == .ok)
        #expect(beside.backgroundOverride?.imagePath != nil)
        #expect(tab.backgroundOverride == nil && mine.backgroundOverride == nil)
    }

    @Test func noneClearsAndShowsEachValue() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "My Photo.png")
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        try #require(name.contains("My Photo"))
        mine.setBackgroundOverride(projectBackgroundValue(path: path))
        try f.send(.backgroundApply, ["none": .bool(true)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [
            .init(label: "Background", before: name, after: ""), .init(label: "Image Opacity", before: "35%", after: ""),
            .init(label: "Terminal Opacity", before: "60%", after: "100% (automatic)"),
        ])
        try f.allow(tab)
        #expect(mine.backgroundOverride == nil)
        let result = try #require(f.answers.last?.result)
        #expect(result == .object(["level": .string("session"), "id": .string(mine.id.uuidString), "changed": .bool(true), "followsNextLevel": .bool(true)]))
        // The user's own picture is named to the user only.
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Photo"))
        #expect(try f.answer(.backgroundApply, ["none": .bool(true)], from: tab, to: store).result(as: ChannelBackgroundEdit.self)?.changed == false)
    }

    @Test func opacityNeedsAPicture() async throws {
        #expect(try f.answer(.backgroundApply, ["opacity": .int(50)], from: tab, to: store).field == "opacity")
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(try f.answer(.backgroundApply, ["opacity": .int(50)], from: tab, to: store).field == "opacity")
        try f.send(.backgroundApply, ["terminal-opacity": .int(50)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [.init(label: "Terminal Opacity", before: "60%", after: "50%")])
        try f.allow(tab)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil).withTerminalOpacity(0.5))
    }

    /// The Project's image isn't on this Mac, and may arrive before the answer (#1304).
    @Test func anOpacityLeavesAMissingImageAlone() async throws {
        mine.restoreBackgroundOverride(projectBackgroundValue(path: nil), pending: true, problem: .missing)
        try f.send(.backgroundApply, ["terminal-opacity": .int(50)], from: tab, to: store)
        try f.allow(tab)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil).withTerminalOpacity(0.5))
        #expect(mine.pendingProjectImage && mine.projectBackgroundImageProblem == .missing)
        try f.send(.backgroundApply, ["terminal-opacity": .int(30)], from: tab, to: store)
        let path = try await world.copy(in: world.paneFolder)
        mine.setBackgroundOverride(mine.backgroundOverride?.withImagePath(path))
        try f.allow(tab)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: path).withTerminalOpacity(0.3))
        try f.send(.backgroundApply, ["none": .bool(true)], from: tab, to: store)
        try f.allow(tab)
        #expect(mine.backgroundOverride == nil)
    }

    @Test func dontAllowKeepsTheBackground() async throws {
        try await loadCatalog()
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        try f.send(.backgroundApply, Self.picture("Sea", "Harbor"), from: tab, to: store)
        let offers = try f.offers(tab)
        offers.decline(try #require(offers.offer).id)
        #expect(f.answers.map(\.status) == [.declined])
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(!FileManager.default.fileExists(atPath: world.paneFolder.path))
    }

    /// Only its folder is checked before asking, so nothing says that it is downloaded again.
    @Test func aDamagedCopyIsDownloadedAgain() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.picture("Sea", "Harbor"), from: tab, to: store)
        let digest = try #require(hosted.builtInImagesOnThisMac().first { $0.image.title == "Harbor" }).digest
        let folder = world.hostedFolder.appendingPathComponent(digest)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try Data("damaged".utf8).write(to: folder.appendingPathComponent(name))
        }
        #expect(try await allowAndWait().status == .ok)
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches).map(\.lastPathComponent) == ["harbor.png"])
        let path = try #require(mine.backgroundOverride?.imagePath)
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == digest)
    }

    /// The copying starts on Allow and ends on a later turn, so a change made right after Allow is
    /// one made while it runs.
    @Test func aChangeWhileCopyingFails() async throws {
        try await loadCatalog()
        try f.send(.backgroundApply, Self.picture("Sea", "Harbor"), from: tab, to: store)
        _ = try await f.answer(after: {
            try f.allow(tab)
            mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        })
        #expect(f.answers.count == 1)
        #expect(f.answers.last?.status == .failed)
        #expect(mine.backgroundOverride == secondBackgroundValue(path: nil))
    }

    // MARK: - What the next level has

    private func setAppWide(_ value: TerminalBackgroundSettings) {
        SettingsPreference.writeBackground(value, defaults: world.testDefaults.defaults)
    }

    private func shown(_ target: any BackgroundOverrideHolder) -> TerminalBackgroundSettings {
        target.effectiveBackground(appWide: store.backgroundGate.settings()).value
    }

    /// A background of its own is complete, so setting one opacity takes the Session's picture away.
    @Test func aTabThatLosesItsSessionsPictureSaysSo() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        mine.setBackgroundOverride(projectBackgroundValue(path: path))
        let name = store.pictureName(path: path)
        try f.send(.backgroundApply, ["terminal-opacity": .int(50), "tab": .string(tab.id.uuidString)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [
            .init(label: "Background", before: "\(name) (automatic)", after: ""),
            .init(label: "Image Opacity", before: "35% (automatic)", after: ""),
            .init(label: "Terminal Opacity", before: "60% (automatic)", after: "50%"),
            .init(label: "Fade Programs\u{2019} Backgrounds", before: "On (automatic)", after: "Off"),
        ])
        try f.allow(tab)
        #expect(shown(tab).imagePath == nil && shown(tab).terminalOpacity == 0.5)
        // The user's own picture is named to the user only.
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Holiday"))
    }

    @Test func aSessionThatLosesThePictureFromSettingsSaysSo() async throws {
        let path = try await world.copy(in: world.appWideFolder, width: 300, named: "Holiday.png")
        setAppWide(appWideBackgroundValue(path: path))
        try f.send(.backgroundApply, ["terminal-opacity": .int(50)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [
            .init(label: "Background", before: "\(store.pictureName(path: path)) (automatic)", after: ""),
            .init(label: "Image Opacity", before: "55% (automatic)", after: ""),
            .init(label: "Terminal Opacity", before: "90% (automatic)", after: "50%"),
        ])
        try f.allow(tab)
        #expect(shown(mine).imagePath == nil)
    }

    @Test func aPictureThatComesBackIsNamed() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        mine.setBackgroundOverride(appWideBackgroundValue(path: path))
        tab.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.5))
        try f.send(.backgroundApply, ["none": .bool(true), "tab": .string(tab.id.uuidString)], from: tab, to: store)
        #expect(try f.question(tab)?.rows == [
            .init(label: "Background", before: "", after: "\(store.pictureName(path: path)) (automatic)"),
            .init(label: "Image Opacity", before: "", after: "55% (automatic)"),
            .init(label: "Terminal Opacity", before: "50%", after: "90% (automatic)"),
        ])
        try f.allow(tab)
        #expect(shown(tab).imagePath == path)
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Holiday"))
    }

    @Test func aFirstPictureOverTheOneFromSettingsShowsBoth() async throws {
        try await loadCatalog()
        let path = try await world.copy(in: world.appWideFolder, width: 300, named: "Holiday.png")
        setAppWide(appWideBackgroundValue(path: path))
        try f.send(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store)
        #expect(try f.question(tab)?.rows == [
            .init(label: "Background", before: "\(store.pictureName(path: path)) (automatic)", after: "Blue Waves (Abstract)"),
            .init(label: "Image Opacity", before: "55% (automatic)", after: "30%"),
            .init(label: "Image Size", before: "Actual Size (automatic)", after: "Fill"),
            .init(label: "Image Position", before: "Bottom Center (automatic)", after: "Center"),
            .init(label: "Terminal Opacity", before: "90% (automatic)", after: "100%"),
        ])
    }

    @Test func anInheritedPictureThatChangedAsksAgain() async throws {
        let first = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        let second = try await world.copy(in: world.paneFolder, width: 301, named: "Garden.png")
        mine.setBackgroundOverride(projectBackgroundValue(path: first))
        try f.send(.backgroundApply, ["terminal-opacity": .int(50), "tab": .string(tab.id.uuidString)], from: tab, to: store)
        mine.setBackgroundOverride(projectBackgroundValue(path: second))
        try f.allow(tab)
        #expect(f.answers.isEmpty && tab.backgroundOverride == nil)
        #expect(try f.question(tab)?.rows.first?.before == "\(store.pictureName(path: second)) (automatic)")
        try f.allow(tab)
        #expect(f.answers.map(\.status) == [.ok])
    }

    /// The rows against what the target really shows before and after Allow, for every mix of
    /// levels: whatever looks different has a row, and every row tells the truth.
    @Test func theRowsAreWhatWillLookDifferent() async throws {
        try await loadCatalog()
        let one = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        let two = try await world.copy(in: world.paneFolder, width: 301, named: "Garden.png")
        let pane = mine.tree.allPanes[0]
        let requests: [[String: ChannelJSON]] = [
            ["none": .bool(true)], ["terminal-opacity": .int(50)], ["opacity": .int(20)], ["opacity": .int(20), "terminal-opacity": .int(50)],
            Self.picture("Abstract", "Blue Waves"), Self.picture("Abstract", "Blue Waves", ["opacity": .int(35), "terminal-opacity": .int(60)]),
        ]
        func texts(_ target: any BackgroundOverrideHolder, new: String?) -> [String: String] {
            let value = shown(target)
            let hasPicture = value.imagePath != nil
            func percent(_ value: Double) -> String { "\(TerminalBackgroundSettings.percent(value))%" }
            let plain = [
                "Background": value.imagePath.map { new ?? store.pictureName(path: $0) } ?? "",
                "Image Opacity": hasPicture ? percent(value.imageOpacity) : "",
                "Image Size": hasPicture ? value.fit.displayName : "",
                "Image Position": hasPicture ? value.position.rawValue.replacingOccurrences(of: "-", with: " ").capitalized : "",
                "Terminal Opacity": percent(value.terminalOpacity),
                "Fade Programs\u{2019} Backgrounds": value.opacityAffectsCells && value.terminalOpacity < 1 ? "On" : "Off",
            ]
            return target.backgroundOverride == nil ? plain.mapValues { $0.isEmpty ? "" : "\($0) (automatic)" } : plain
        }
        func bare(_ text: String?) -> String { (text ?? "").replacingOccurrences(of: " (automatic)", with: "") }

        var asked = 0
        for appWide in [TerminalBackgroundSettings.off, projectBackgroundValue(path: two)] {
            for session in [nil, secondBackgroundValue(path: nil), appWideBackgroundValue(path: one)] {
                for paneValue in [nil, secondBackgroundValue(path: two)] {
                    for tabValue in [nil, TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 1, opacityAffectsCells: true), projectBackgroundValue(path: one)] {
                        for ofTab in [false, true] where ofTab || (paneValue == nil && tabValue == nil) {
                            for request in requests {
                                setAppWide(appWide)
                                mine.setBackgroundOverride(session)
                                pane.setBackgroundOverride(paneValue)
                                tab.setBackgroundOverride(tabValue)
                                let target: any BackgroundOverrideHolder = ofTab ? tab : mine
                                let args = ofTab ? request.merging(["tab": .string(tab.id.uuidString)]) { $1 } : request
                                let what = Comment(rawValue: "\(appWide) | \(String(describing: session)) | \(String(describing: paneValue)) | \(String(describing: tabValue)) | \(args)")
                                let before = texts(target, new: nil)
                                try f.send(.backgroundApply, args, from: tab, to: store)
                                guard let rows = try f.question(tab)?.rows else {
                                    #expect(texts(target, new: nil) == before, what)
                                    continue
                                }
                                asked += 1
                                #expect(texts(target, new: nil) == before, what)
                                #expect(try await allowAndWait().status == .ok, what)
                                let after = texts(target, new: request["background-set"] == nil ? nil : "Blue Waves (Abstract)")

                                #expect(!rows.isEmpty && Set(rows.map(\.label)).count == rows.count, what)
                                for row in rows {
                                    #expect(row.before == before[row.label] && row.after == after[row.label], what)
                                    #expect(row.before != row.after, what)
                                }
                                var different = Set(before.keys.filter { bare(before[$0]) != bare(after[$0]) })
                                // How a picture is laid out is part of its coming and going, and at 100% nothing fades.
                                if before["Background"] == "" || after["Background"] == "" { different.subtract(["Image Size", "Image Position"]) }
                                if bare(after["Terminal Opacity"]) == "100%" { different.remove("Fade Programs\u{2019} Backgrounds") }
                                #expect(different.isSubset(of: rows.map(\.label)), what)
                            }
                        }
                    }
                }
            }
        }
        #expect(asked > 150)
    }
}
