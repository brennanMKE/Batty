// ProgramBackgroundTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

/// `background.apply` and `background.list` from a program in a remote terminal. Only applying one
/// of Batty's own pictures may download, that picture alone, and no answer tells which pictures
/// were already here.
@MainActor
struct ProgramBackgroundTests {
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

    /// Applies a picture and waits for the answer that ends the copying.
    private func apply(_ args: [String: ChannelJSON]) async throws -> ChannelAnswer {
        let count = f.answers.count
        let answer = try await f.answer(after: { try f.send(.backgroundApply, args, from: tab, to: store) })
        #expect(f.answers.count == count + 1)
        #expect(tab.remote?.notice == nil)
        return answer
    }

    private static let redURL = URL(string: "https://batty.sstools.co/backgrounds/red.png")!
    private static let red = picture("Abstract", "Red Waves")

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

    @Test(arguments: [false, true])
    func aPictureIsDownloadedAndSetAtOnce(isRelaunched: Bool) async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        if isRelaunched { relaunch() }
        // A catalog check would be due.
        await world.clock.advance(by: .seconds(HostedBackgroundsModel.refreshInterval * 2))
        let fetches = world.catalogFetcher.requests.count
        let answer = try await apply(Self.red.merging(["opacity": .int(45)]) { $1 })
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

    @Test func aFailedDownloadChangesNothingAndSaysSo() async throws {
        try await loadCatalog(downloading: [])
        world.catalogFetcher.set(.failure(.unreachable), for: Self.redURL)
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        let answer = try await apply(Self.red)
        #expect(answer.status == .failed && answer.message == AppStateStore.pictureNotSet && answer.result == nil)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil))
    }

    /// Applies Red Waves and returns once its download has started; it is held until released.
    private func holdTheDownload(_ more: [String: ChannelJSON] = [:]) async throws {
        world.catalogFetcher.hold(Self.redURL)
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.red.merging(more) { $1 }, from: tab, to: store)
        #expect(await world.catalogFetcher.waitForRequests(fetches + 1))
        #expect(f.answers.isEmpty)
    }

    /// The next change of `session`'s background, as an event.
    private func nextBackground(of session: SessionRuntime) -> AsyncMailbox<Void> {
        let changes = AsyncMailbox<Void>()
        withObservationTracking { _ = session.backgroundOverride } onChange: { changes.put(()) }
        return changes
    }

    @Test func aChangeWhileDownloadingSaysWhy() async throws {
        try await loadCatalog(downloading: [])
        try await holdTheDownload()
        mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed && answer.message == "the background was changed meanwhile")
        #expect(mine.backgroundOverride == secondBackgroundValue(path: nil))
    }

    @Test func neverDuringADownloadSetsNothing() async throws {
        try await loadCatalog(downloading: [])
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        try await holdTheDownload()
        RemoteHostRequestPolicyStore.setProgramPolicy(.never, pin: ProgramChangeFixture.server.pin, defaults: world.testDefaults.defaults)
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .declined && answer.result == nil)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil))
    }

    /// Only pictures on batty.sstools.co may be named or fetched.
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
        try await holdTheDownload()
        try f.send(.backgroundApply, Self.red.merging(["tab": .string(beside.id.uuidString)]) { $1 }, from: beside, to: store)
        _ = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        if f.answers.count < 2 { _ = try await f.answer(after: {}) }
        #expect(f.answers.map(\.status) == [.ok, .ok])
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches) == [Self.redURL])
        #expect(mine.backgroundOverride?.imagePath != nil && mine.backgroundOverride?.imagePath == beside.backgroundOverride?.imagePath)
    }

    @Test func aCancelledDownloadChangesNothingAndSaysSo() async throws {
        try await loadCatalog(downloading: [])
        try await holdTheDownload()
        let answer = try await f.answer(after: {
            hosted.cancelFetch(HostedImageKey(url: Self.redURL))
            world.catalogFetcher.release(Self.redURL)
        })
        #expect(answer.status == .failed && answer.message == AppStateStore.pictureNotSet)
        #expect(mine.backgroundOverride == nil)
    }

    @Test func theTargetClosingWhileDownloadingChangesNothingElse() async throws {
        try await loadCatalog(downloading: [])
        try await holdTheDownload(["tab": .string(beside.id.uuidString)])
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
        guard case .perform(let perform) = store.prepareProgramChange(.backgroundApply(apply), requestID: UUID(), at: location) else {
            Issue.record("not done at once")
            return
        }
        let failed = AsyncMailbox<Bool>()
        perform { outcome in
            if case .failed = outcome { failed.put(true) } else { failed.put(false) }
        }
        #expect(await world.catalogFetcher.waitForRequests(fetches + 1))
        store.windows[0].removeSession(id: mine.id)
        world.catalogFetcher.release(Self.redURL)
        #expect(await failed.next() == true)
        #expect(mine.backgroundOverride == nil && other.backgroundOverride == nil)
    }

    /// Nobody agreed to the change, so what let it through must still hold when it is made.
    @Test(arguments: ["closed", "observes", "moved"])
    func theAskingTabLosingItsPlaceWhileDownloadingSetsNothing(_ how: String) async throws {
        try await loadCatalog(downloading: [])
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        try await holdTheDownload()
        switch how {
        case "closed":
            store.windows[0].closeTab(id: tab.id)
            #expect(store.tabRuntime(id: tab.id) == nil)
        case "observes":
            tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.observer)))
        default:
            mine.tree.allPanes[0].tabs.removeAll { $0.id == tab.id }
            other.tree.allPanes[0].tabs.append(tab)
        }
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed && answer.result == nil)
        #expect(answer.message == "Batty stopped controlling this terminal meanwhile, so the background is unchanged")
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil) && other.backgroundOverride == nil)
    }

    @Test func aDownloadThatOutlastsTheAnswerStillSetsThePicture() async throws {
        try await loadCatalog(downloading: [])
        try await holdTheDownload()
        try f.giveUp(on: tab, in: store)
        #expect(mine.backgroundOverride == nil)
        let changes = nextBackground(of: mine)
        world.catalogFetcher.release(Self.redURL)
        #expect(await changes.next() != nil)
        #expect(mine.backgroundOverride?.imagePath != nil)
    }

    /// Batty compares pictures by the downloaded copy, so without it the same picture is fetched again.
    @Test func aPictureInUseWhoseCopyIsGoneIsDownloadedAgain() async throws {
        try await loadCatalog()
        let blue = Self.picture("Abstract", "Blue Waves")
        #expect(try await apply(blue).status == .ok)
        let shown = mine.backgroundOverride
        try removeCopy(of: "Blue Waves")
        let fetches = world.catalogFetcher.requests.count
        #expect(try await apply(blue).status == .ok)
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches).map(\.lastPathComponent) == ["blue.png"])
        #expect(mine.backgroundOverride == shown)
    }

    /// Whatever a program can hear, for a downloaded picture and a missing one.
    @Test func noAnswerTellsWhatIsDownloaded() async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        func heard(_ title: String) async throws -> [String] {
            var heard: [String] = []
            func hear(_ answer: ChannelAnswer, _ status: ChannelStatus) throws {
                #expect(answer.status == status)
                heard.append(try lastBytes().replacingOccurrences(of: title, with: "TITLE"))
            }
            try hear(f.answer(.backgroundApply, Self.picture("Sea", title), from: tab, to: store), .invalid)
            try hear(await apply(Self.picture("Abstract", title)), .ok)
            #expect(mine.backgroundOverride?.imagePath != nil)
            try hear(f.answer(.backgroundApply, Self.picture("Abstract", title), from: tab, to: store), .ok)
            try hear(f.answer(.backgroundApply, ["none": .bool(true)], from: tab, to: store), .ok)
            return heard
        }
        let list = try { _ = try self.list("Abstract"); return try lastBytes() }()
        #expect(try await heard("Blue Waves") == heard("Red Waves"))
        _ = try self.list("Abstract")
        #expect(try lastBytes() == list)
    }

    // MARK: - Applying

    @Test func setsTheCopy() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        let digest = try #require(HostedImageStore.records(in: world.hostedFolder).first { $0.url.absoluteString.hasSuffix("blue.png") }).digest
        let answer = try await apply(Self.picture("Abstract", "Blue Waves", ["terminal-opacity": .int(70)]))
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

        // The picture is there now, so only the rest changes, and the copy stays.
        #expect(try f.answer(.backgroundApply, Self.picture("Abstract", "Blue Waves", ["opacity": .int(30)]), from: tab, to: store)
            .result(as: ChannelBackgroundEdit.self)?.changed == false)
        _ = try f.answer(.backgroundApply, Self.picture("Abstract", "Blue Waves", ["opacity": .int(45)]), from: tab, to: store)
        #expect(mine.backgroundOverride == value.withImageOpacity(0.45))
    }

    @Test func setsAnotherTabOfTheSession() async throws {
        try await loadCatalog()
        let answer = try await apply(Self.picture("Sea", "Harbor", ["tab": .string(beside.id.uuidString)]))
        #expect(answer.status == .ok)
        #expect(beside.backgroundOverride?.imagePath != nil)
        #expect(tab.backgroundOverride == nil && mine.backgroundOverride == nil)
    }

    @Test func noneClearsAndNamesNothing() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "My Photo.png")
        try #require(path.contains("My Photo"))
        mine.setBackgroundOverride(projectBackgroundValue(path: path))
        _ = try f.answer(.backgroundApply, ["none": .bool(true)], from: tab, to: store)
        #expect(mine.backgroundOverride == nil)
        let result = try #require(f.answers.last?.result)
        #expect(result == .object(["level": .string("session"), "id": .string(mine.id.uuidString), "changed": .bool(true), "followsNextLevel": .bool(true)]))
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Photo"))
        #expect(try f.answer(.backgroundApply, ["none": .bool(true)], from: tab, to: store).result(as: ChannelBackgroundEdit.self)?.changed == false)
    }

    @Test func opacityNeedsAPicture() async throws {
        #expect(try f.answer(.backgroundApply, ["opacity": .int(50)], from: tab, to: store).field == "opacity")
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(try f.answer(.backgroundApply, ["opacity": .int(50)], from: tab, to: store).field == "opacity")
        _ = try f.answer(.backgroundApply, ["terminal-opacity": .int(50)], from: tab, to: store)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil).withTerminalOpacity(0.5))
    }

    /// The Project's image isn't on this Mac, and may still arrive (#1304).
    @Test func anOpacityLeavesAMissingImageAlone() throws {
        mine.restoreBackgroundOverride(projectBackgroundValue(path: nil), pending: true, problem: .missing)
        _ = try f.answer(.backgroundApply, ["terminal-opacity": .int(50)], from: tab, to: store)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil).withTerminalOpacity(0.5))
        #expect(mine.pendingProjectImage && mine.projectBackgroundImageProblem == .missing)
        _ = try f.answer(.backgroundApply, ["none": .bool(true)], from: tab, to: store)
        #expect(mine.backgroundOverride == nil)
    }

    /// Only its folder is checked first, so nothing says that it is downloaded again.
    @Test func aDamagedCopyIsDownloadedAgain() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        let digest = try #require(hosted.builtInImagesOnThisMac().first { $0.image.title == "Harbor" }).digest
        let folder = world.hostedFolder.appendingPathComponent(digest)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try Data("damaged".utf8).write(to: folder.appendingPathComponent(name))
        }
        #expect(try await apply(Self.picture("Sea", "Harbor")).status == .ok)
        #expect(world.catalogFetcher.requestedURLs.dropFirst(fetches).map(\.lastPathComponent) == ["harbor.png"])
        let path = try #require(mine.backgroundOverride?.imagePath)
        #expect(TerminalBackgroundImageImporter.digest(ofPath: path) == digest)
    }

    /// The copying ends on a later turn, so a change made right after the request is one made while
    /// it runs.
    @Test func aChangeWhileCopyingFails() async throws {
        try await loadCatalog()
        let answer = try await f.answer(after: {
            try f.send(.backgroundApply, Self.picture("Sea", "Harbor"), from: tab, to: store)
            mine.setBackgroundOverride(secondBackgroundValue(path: nil))
        })
        #expect(f.answers.count == 1)
        #expect(answer.status == .failed && answer.message == "the background was changed meanwhile")
        #expect(mine.backgroundOverride == secondBackgroundValue(path: nil))
    }

    // MARK: - A Pane

    /// Puts a second Pane with `tabs` beside the asking one.
    private func addPane(_ tabs: [TabRuntime]) -> PaneRuntime {
        addPane(PaneRuntime(tabs: tabs))
    }

    private func addPane(_ pane: PaneRuntime) -> PaneRuntime {
        mine.tree.root = .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: mine.tree.root, right: .leaf(pane))
        return pane
    }

    private static func naming(_ pane: PaneRuntime, _ more: [String: ChannelJSON] = [:]) -> [String: ChannelJSON] {
        more.merging(["pane": .array([.string(pane.id.uuidString)])]) { $1 }
    }

    private func changed(_ args: [String: ChannelJSON]) throws -> Bool? {
        try f.answer(.backgroundApply, args, from: tab, to: store).result(as: ChannelBackgroundEdit.self)?.changed
    }

    @Test func setsAPaneAndClearsItsServerTabsOwn() async throws {
        try await loadCatalog()
        let own = mine.tree.allPanes[0]
        let next = addPane([f.remoteTab(title: "build"), f.localTab()])
        mine.setBackgroundOverride(appWideBackgroundValue(path: nil))
        own.setBackgroundOverride(secondBackgroundValue(path: nil))
        beside.setBackgroundOverride(projectBackgroundValue(path: nil))
        for tab in next.tabs { tab.setBackgroundOverride(projectBackgroundValue(path: nil)) }

        let answer = try await apply(Self.naming(next, Self.picture("Sea", "Harbor", ["terminal-opacity": .int(70)])))
        #expect(answer.result == .object([
            "level": .string("pane"), "id": .string(next.id.uuidString), "changed": .bool(true), "followsNextLevel": .bool(false),
            "set": .string("Sea"), "image": .string("Harbor"), "terminalOpacityPercent": .int(70),
        ]))
        #expect(next.backgroundOverride?.imagePath != nil && next.backgroundOverride?.terminalOpacity == 0.7)
        #expect(next.tabs[0].backgroundOverride == nil)
        #expect(next.tabs[1].backgroundOverride == projectBackgroundValue(path: nil))
        #expect(mine.backgroundOverride == appWideBackgroundValue(path: nil))
        #expect(own.backgroundOverride == secondBackgroundValue(path: nil))
        #expect(beside.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(other.backgroundOverride == nil)
    }

    @Test func noneOnAPaneClearsItsTabsToo() throws {
        let own = mine.tree.allPanes[0]
        mine.setBackgroundOverride(appWideBackgroundValue(path: nil))
        own.setBackgroundOverride(secondBackgroundValue(path: nil))
        beside.setBackgroundOverride(projectBackgroundValue(path: nil))
        let none = Self.naming(own, ["none": .bool(true)])
        #expect(try changed(none) == true)
        #expect(own.backgroundOverride == nil && beside.backgroundOverride == nil)
        #expect(mine.backgroundOverride == appWideBackgroundValue(path: nil))
        #expect(try changed(none) == false)

        beside.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(try changed(none) == true)
        #expect(beside.backgroundOverride == nil)
    }

    /// A server can't name these with `tab` either, and isn't told that they have a background.
    @Test func tabsOfOtherComputersKeepTheirOwnUnmentioned() async throws {
        try await loadCatalog()
        let others = [f.localTab(), f.remoteTab(ProgramChangeFixture.otherServer)]
        let next = addPane([f.remoteTab(title: "build")] + others)
        for tab in others { tab.setBackgroundOverride(projectBackgroundValue(path: nil)) }
        let none = Self.naming(next, ["none": .bool(true)])
        #expect(try changed(none) == false)
        #expect(try changed(Self.naming(next, ["terminal-opacity": .int(70)])) == true)
        #expect(try changed(Self.naming(next, ["terminal-opacity": .int(70)])) == false)
        #expect(next.backgroundOverride?.terminalOpacity == 0.7)
        #expect(others.allSatisfy { $0.backgroundOverride == projectBackgroundValue(path: nil) })
        #expect(try await apply(Self.naming(next, Self.picture("Sea", "Harbor"))).status == .ok)
        #expect(next.backgroundOverride?.imagePath != nil)
        #expect(others.allSatisfy { $0.backgroundOverride == projectBackgroundValue(path: nil) })
        #expect(try changed(none) == true)
        #expect(next.backgroundOverride == nil)
        #expect(others.allSatisfy { $0.backgroundOverride == projectBackgroundValue(path: nil) })
    }

    @Test func theSameValueStillClearsATabsOwn() async throws {
        try await loadCatalog()
        let own = mine.tree.allPanes[0]
        let harbor = Self.naming(own, Self.picture("Sea", "Harbor"))
        #expect(try await apply(harbor).status == .ok)
        let value = try #require(own.backgroundOverride)
        #expect(try changed(harbor) == false)
        beside.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(try changed(harbor) == true)
        #expect(beside.backgroundOverride == nil && own.backgroundOverride == value)
    }

    /// The sheet starts from what the active Tab shows, a command from the level it names.
    @Test func anOpacityStartsFromThePanesOwnValue() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        let own = mine.tree.allPanes[0]
        own.setBackgroundOverride(secondBackgroundValue(path: path))
        tab.setBackgroundOverride(projectBackgroundValue(path: nil))
        #expect(own.activeTab === tab)
        #expect(try changed(Self.naming(own, ["opacity": .int(25)])) == true)
        #expect(own.backgroundOverride == secondBackgroundValue(path: path).withImageOpacity(0.25))
        #expect(tab.backgroundOverride == nil)
    }

    @Test func aPaneFromPaneSplitIsFoundByItsTerminalsID() throws {
        let opened = f.remoteTab(title: "build")
        opened.remote?.apply(RemoteTerminalSnapshot(terminalID: "t2", connection: .live(.controller)))
        try #require(opened.remote?.terminalID == "t2")
        let next = addPane([opened])
        let answer = try f.answer(.backgroundApply, ["terminal-opacity": .int(70), "pane": .array([.string("t2")])], from: tab, to: store)
        let edit = try #require(answer.result(as: ChannelBackgroundEdit.self))
        #expect(edit.level == "pane" && edit.id == next.id && edit.changed)
        #expect(next.backgroundOverride?.terminalOpacity == 0.7)
        #expect(mine.tree.allPanes[0].backgroundOverride == nil && opened.backgroundOverride == nil)
    }

    @Test func aForeignOrViewPaneIsInvalid() throws {
        let local = addPane([f.localTab()])
        let elsewhere = addPane([f.remoteTab(ProgramChangeFixture.otherServer)])
        let view = addPane(PaneRuntime(kind: .systemMetrics, contentFactory: { _ in nil }))
        let named = [local, elsewhere, view, other.tree.allPanes[0]]
        for pane in named where pane.kind == .terminal { pane.setBackgroundOverride(projectBackgroundValue(path: nil)) }
        let heard = try (named.map(\.id) + [beside.id, UUID()]).map { id in
            let answer = try f.answer(.backgroundApply, ["none": .bool(true), "pane": .array([.string(id.uuidString)])], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "pane")
            return try lastBytes()
        }
        #expect(Set(heard).count == 1)
        for pane in named where pane.kind == .terminal { #expect(pane.backgroundOverride == projectBackgroundValue(path: nil)) }
    }

    @Test func aTabsBackgroundSetWhileDownloadingIsKept() async throws {
        try await loadCatalog(downloading: [])
        let own = mine.tree.allPanes[0]
        tab.setBackgroundOverride(appWideBackgroundValue(path: nil))
        try await holdTheDownload(Self.naming(own))
        beside.setBackgroundOverride(projectBackgroundValue(path: nil))
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed && answer.message == "the background was changed meanwhile")
        #expect(beside.backgroundOverride == projectBackgroundValue(path: nil) && tab.backgroundOverride == appWideBackgroundValue(path: nil))
        #expect(own.backgroundOverride == nil)
    }

    /// The Pane stays, but by then it holds nothing that the server may name.
    @Test func aPaneThatLosesTheServersTabsWhileDownloadingStaysAsItIs() async throws {
        try await loadCatalog(downloading: [])
        let next = addPane([f.remoteTab(title: "build"), f.localTab()])
        try await holdTheDownload(Self.naming(next))
        next.tabs.removeAll { $0.remote != nil }
        let answer = try await f.answer(after: { world.catalogFetcher.release(Self.redURL) })
        #expect(answer.status == .failed && answer.result == nil)
        #expect(answer.message == "that Pane or Tab isn't in this Session any more, so the background is unchanged")
        #expect(next.backgroundOverride == nil)
    }

    // MARK: - What the next level has

    private func shown(_ target: any BackgroundOverrideHolder) -> TerminalBackgroundSettings {
        target.effectiveBackground(appWide: store.backgroundGate.settings()).value
    }

    /// A background of its own is complete, so setting one opacity takes the Session's picture away.
    @Test func aTabThatLosesItsSessionsPictureNamesNothing() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        mine.setBackgroundOverride(projectBackgroundValue(path: path))
        _ = try f.answer(.backgroundApply, ["terminal-opacity": .int(50), "tab": .string(tab.id.uuidString)], from: tab, to: store)
        #expect(shown(tab).imagePath == nil && shown(tab).terminalOpacity == 0.5)
        #expect(mine.backgroundOverride?.imagePath == path)
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Holiday"))
    }

    @Test func aPictureThatComesBackIsNotNamed() async throws {
        let path = try await world.copy(in: world.paneFolder, width: 300, named: "Holiday.png")
        mine.setBackgroundOverride(appWideBackgroundValue(path: path))
        tab.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.5))
        _ = try f.answer(.backgroundApply, ["none": .bool(true), "tab": .string(tab.id.uuidString)], from: tab, to: store)
        #expect(shown(tab).imagePath == path)
        #expect(!String(decoding: try #require(f.bytes.last), as: UTF8.self).contains("Holiday"))
    }
}
