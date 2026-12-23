// ProgramBackgroundTests.swift

@testable import BattyChannelCore
@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

/// `background.apply` and `background.list` from a program in a remote terminal. Pictures are
/// downloaded first, as the user would; a request itself must fetch nothing.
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

    private static func image(_ title: String, _ id: String, described: Bool) -> [String: Any] {
        var image = ["title": title, "full": "\(id).png", "thumbnail": "\(id)-thumb.png"]
        if described { image["description"] = "About \(title)" }
        return image
    }

    /// The built-in catalog, loaded, with **Blue Waves** and **Harbor** downloaded and **Red Waves** not.
    private func loadCatalog(downloading titles: [String] = ["Blue Waves", "Harbor"], described: Bool = false) async throws {
        let sets: [[String: Any]] = [
            ["name": "Abstract", "images": [Self.image("Blue Waves", "blue", described: described), Self.image("Red Waves", "red", described: described)]],
            ["name": "Sea", "images": [Self.image("Harbor", "harbor", described: described)]],
        ]
        world.catalogFetcher.set(.ok(CatalogJSON.data(["sets": sets])), for: BackgroundCatalog.builtInURL)
        for (index, id) in ["blue", "red", "harbor"].enumerated() {
            let url = URL(string: "https://batty.sstools.co/backgrounds/\(id).png")!
            world.catalogFetcher.set(.ok(try BackgroundTestImage.encoded(width: 64 + index)), for: url)
        }
        await hosted.browseAppeared()
        for image in try #require(hosted.catalogs.first?.catalog).allImages where titles.contains(image.title) {
            try #require(await hosted.select(image).value != nil)
        }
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

    // MARK: - The list

    private func list(_ set: String? = nil) throws -> ChannelBackgroundList {
        let answer = try f.answer(.backgroundList, set.map { ["set": .string($0)] } ?? [:], from: tab, to: store)
        #expect(answer.status == .ok)
        return try #require(answer.result(as: ChannelBackgroundList.self))
    }

    @Test func onlyDownloadedBuiltInPicturesAreListed() async throws {
        try await loadCatalog()
        let fetches = world.catalogFetcher.requests.count
        let blue = ChannelBackgroundList.Image(set: "Abstract", title: "Blue Waves")
        #expect(try list() == ChannelBackgroundList(images: [blue, .init(set: "Sea", title: "Harbor")]))
        #expect(try list("abstract").images == [blue])
        #expect(try list("No Such Set").images.isEmpty)
        #expect(world.catalogFetcher.requests.count == fetches)
    }

    @Test func descriptionsComeOnlyWithASet() async throws {
        try await loadCatalog(described: true)
        #expect(try list() == ChannelBackgroundList(
            images: [.init(set: "Abstract", title: "Blue Waves"), .init(set: "Sea", title: "Harbor")], note: ChannelBackgroundList.nameASetNote))
        #expect(try list("abstract") == ChannelBackgroundList(
            images: [.init(set: "Abstract", title: "Blue Waves", description: "About Blue Waves")], note: BackgroundListReply.authorsNote))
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
        for marker in digests + ["/", "http", "png", "digest", "download"] { #expect(!text.contains(marker), "\(marker)") }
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
        let added = URL(string: "https://catalogs.example.com/catalog.json")!
        try HostedCatalogServer(fetcher: world.catalogFetcher).serve(added)
        #expect(await hosted.addCatalog(added.absoluteString) == .success(added))
        let theirs = try #require(hosted.catalogs.last?.catalog?.sets.first)
        try #require(await hosted.select(theirs.images[0]).value != nil)
        _ = try await world.copy(in: world.appWideFolder, width: 300, named: "HIDDEN-PHOTO.png")
        await store.backgroundImages.refresh()
        let own = try #require(store.backgroundImages.entries.first)

        #expect(try list().images.map(\.set) == ["Abstract", "Sea"])
        var answers: [Data] = []
        for (set, title) in [(theirs.name, theirs.images[0].title), (AppStateStore.myImagesSetName, own.name), ("No Such Set", "Nothing")] {
            #expect(try list(set).images.isEmpty)
            let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "background-set")
            answers.append(try #require(f.bytes.last))
        }
        #expect(answers.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("HIDDEN") })
    }

    @Test func aPictureThatIsNotHereIsInvalidAndNotFetched() async throws {
        try await loadCatalog(downloading: ["Blue Waves"])
        let fetches = world.catalogFetcher.requests.count
        for (set, title, field) in [("Abstract", "Red Waves", "background-image"), ("Abstract", "Nothing", "background-image"),
                                    ("Sea", "Harbor", "background-set"), ("Nothing", "Harbor", "background-set")] {
            let answer = try f.answer(.backgroundApply, Self.picture(set, title), from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == field, "\(set), \(title)")
        }
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(mine.backgroundOverride == nil)
    }

    @Test func anUnloadedCatalogIsNotLoaded() throws {
        #expect(try list().images.isEmpty)
        #expect(try f.answer(.backgroundApply, Self.picture("Abstract", "Blue Waves"), from: tab, to: store).field == "background-set")
        #expect(world.catalogFetcher.requests.isEmpty)
        #expect(hosted.catalogs.isEmpty && !hosted.hasBrowsed)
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

    @Test func aMissingCopyFailsAndChangesNothing() async throws {
        try await loadCatalog()
        mine.setBackgroundOverride(projectBackgroundValue(path: nil))
        let fetches = world.catalogFetcher.requests.count
        try f.send(.backgroundApply, Self.picture("Sea", "Harbor"), from: tab, to: store)
        // Its folder is still there, so only the check of the file itself finds this.
        let digest = try #require(hosted.builtInImagesOnThisMac().first { $0.image.title == "Harbor" }).digest
        let folder = world.hostedFolder.appendingPathComponent(digest)
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try Data("damaged".utf8).write(to: folder.appendingPathComponent(name))
        }
        let answer = try await allowAndWait()
        #expect(answer.status == .failed && answer.result == nil)
        #expect(mine.backgroundOverride == projectBackgroundValue(path: nil))
        #expect(world.catalogFetcher.requests.count == fetches)
        #expect(try f.offers(tab).isBusy == false)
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
