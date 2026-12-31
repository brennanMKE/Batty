// SessionNameCacheTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct SessionNameCacheTests {

    private func makeTempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-name-cache-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test func lookupReturnsNilForEmptyCache() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        #expect(cache.lookup(path: "/Users/test/Developer/Batty") == nil)
    }

    @Test func lookupReturnsNilForEmptyPath() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "Batty")
        #expect(cache.lookup(path: "") == nil)
    }

    @Test func recordThenLookupRoundTripsName() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "Batty")
        #expect(cache.lookup(path: "/Users/test/Developer/Batty") == "Batty")
    }

    @Test func recordIgnoresEmptyName() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "")
        cache.record(path: "/Users/test/Developer/Batty", name: "   ")
        #expect(cache.lookup(path: "/Users/test/Developer/Batty") == nil)
    }

    @Test func recordIgnoresEmptyPath() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "", name: "Batty")
        #expect(cache.snapshot().isEmpty)
    }

    @Test func recordTrimsName() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/work/p", name: "  Batty  ")
        #expect(cache.lookup(path: "/work/p") == "Batty")
    }

    @Test func savePersistsToDiskForFreshInstance() async throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "Batty")
        cache.save()

        #expect(FileManager.default.fileExists(atPath: url.path))

        let reloaded = SessionNameCache(fileURL: url, debounce: .zero)
        #expect(reloaded.lookup(path: "/Users/test/Developer/Batty") == "Batty")
    }

    @Test func lruEvictsOldestWhenInsertingPastCap() {
        let url = makeTempURL()
        defer { cleanup(url) }
        var ticks: TimeInterval = 0
        let clock: () -> Date = {
            ticks += 1
            return Date(timeIntervalSince1970: ticks)
        }
        let cache = SessionNameCache(fileURL: url, debounce: .zero, clock: clock)

        for i in 0..<100 {
            cache.record(path: "/path/\(i)", name: "name-\(i)")
        }
        #expect(cache.entryCount == 100)
        #expect(cache.lookup(path: "/path/0") == "name-0")

        cache.record(path: "/path/100", name: "name-100")

        #expect(cache.entryCount == 100)
        #expect(cache.lookup(path: "/path/100") == "name-100")
    }

    @Test func lruEvictsEntryWithOldestLastUsedAt() {
        let url = makeTempURL()
        defer { cleanup(url) }
        var ticks: TimeInterval = 0
        let clock: () -> Date = {
            ticks += 1
            return Date(timeIntervalSince1970: ticks)
        }
        let cache = SessionNameCache(fileURL: url, debounce: .zero, clock: clock)

        cache.record(path: "/work/a", name: "a")
        cache.record(path: "/work/b", name: "b")
        for i in 0..<98 {
            cache.record(path: "/path/\(i)", name: "name-\(i)")
        }
        #expect(cache.entryCount == 100)

        _ = cache.lookup(path: "/work/a")

        cache.record(path: "/work/new", name: "new")

        #expect(cache.entryCount == 100)
        #expect(cache.lookup(path: "/work/a") == "a")
        #expect(cache.lookup(path: "/work/b") == nil)
        #expect(cache.lookup(path: "/work/new") == "new")
    }

    @Test func corruptFileRecoversToEmptySilently() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data("not valid json {{{".utf8).write(to: url)

        let cache = SessionNameCache(fileURL: url, debounce: .zero)

        #expect(cache.entryCount == 0)
        #expect(cache.lookup(path: "/work/anywhere") == nil)

        cache.record(path: "/work/p", name: "n")
        cache.save()
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: url.appendingPathExtension("bak")) == Data("not valid json {{{".utf8))

        let reloaded = SessionNameCache(fileURL: url, debounce: .zero)
        #expect(reloaded.lookup(path: "/work/p") == "n")
    }

    @Test func missingFileTreatedAsEmpty() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        #expect(cache.entryCount == 0)
    }

    @Test func renameOfDefaultNamedSessionStillWritesCacheForNonDefaultNewTitle() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        let store = AppStateStore(nameCache: cache)
        let session = store.sessions[0]
        session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = "/Users/test/Developer/Batty"

        store.renameSession(id: session.id, to: "Batty")

        #expect(cache.lookup(path: "/Users/test/Developer/Batty") == "Batty")
    }

    @Test func renameToDefaultNameDoesNotWriteCache() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        let store = AppStateStore(nameCache: cache)
        let session = store.sessions[0]
        session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = "/Users/test/Developer/Batty"

        store.renameSession(id: session.id, to: "Session 7")

        #expect(cache.lookup(path: "/Users/test/Developer/Batty") == nil)
    }

    @Test func renameWithEmptyCWDDoesNotWriteCache() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        let store = AppStateStore(nameCache: cache)
        let session = store.sessions[0]

        store.renameSession(id: session.id, to: "Batty")

        #expect(cache.snapshot().isEmpty)
    }

    @Test func addSessionAppliesCachedNameOnCWDHit() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "Batty")
        let store = AppStateStore(nameCache: cache)
        let source = store.sessions[0]
        source.focusedPaneAnyKind.activeTab?.terminal.configuration.workingDirectory = "/Users/test/Developer/Batty"

        let created = store.addSession()!

        #expect(created.title == "Batty")
    }

    @Test func addSessionUsesDefaultTitleOnCacheMiss() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        let store = AppStateStore(nameCache: cache)
        let source = store.sessions[0]
        source.focusedPaneAnyKind.activeTab?.terminal.configuration.workingDirectory = "/Users/test/Unknown"

        let created = store.addSession()!

        #expect(created.title == "Session 2")
    }

    @Test func addSessionRespectsExplicitTitleOverCache() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero)
        cache.record(path: "/Users/test/Developer/Batty", name: "Batty")
        let store = AppStateStore(nameCache: cache)
        let source = store.sessions[0]
        source.focusedPaneAnyKind.activeTab?.terminal.configuration.workingDirectory = "/Users/test/Developer/Batty"

        let created = store.addSession(title: "Custom")!

        #expect(created.title == "Custom")
    }

    @Test func recordIgnoresHomeDirectory() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        cache.record(path: "/Users/test", name: "Home Stuff")
        cache.record(path: "/Users/test/", name: "Home Stuff")
        #expect(cache.entryCount == 0)
    }

    @Test func recordIgnoresRootDirectory() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        cache.record(path: "/", name: "Root")
        cache.record(path: "/tmp", name: "Temp")
        cache.record(path: "/Volumes", name: "Volumes")
        #expect(cache.entryCount == 0)
    }

    @Test func loadDropsAPersistedHomeEntryAndTheNextSaveOmitsIt() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let now = Date(timeIntervalSince1970: 1_000)
        let file = SessionNameCacheFile(entries: [
            SessionNameCacheEntry(path: "/Users/test", name: "Home Stuff", lastUsedAt: now),
            SessionNameCacheEntry(path: "/", name: "Root", lastUsedAt: now),
            SessionNameCacheEntry(path: "/Users/test/Developer/Batty", name: "Batty", lastUsedAt: now),
        ])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SessionNameCacheFile.prettyEncoder.encode(file).write(to: url)

        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        #expect(cache.entryCount == 1)

        cache.record(path: "/Users/test/Developer/Widget", name: "Widget")
        cache.save()

        let decoded = try SessionNameCacheFile.decoder.decode(SessionNameCacheFile.self, from: Data(contentsOf: url))
        #expect(Set(decoded.entries.map(\.path)) == ["/Users/test/Developer/Batty", "/Users/test/Developer/Widget"])
    }

    @Test func renameSessionAtHomeDoesNotWriteCache() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        let store = AppStateStore(nameCache: cache)
        let session = store.sessions[0]
        session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = "/Users/test"

        store.renameSession(id: session.id, to: "Home Stuff")

        #expect(session.title == "Home Stuff")
        #expect(session.titleOverride == true)
        #expect(cache.snapshot().isEmpty)
    }

    @Test func addSessionAtHomeUsesDefaultTitleDespiteStaleEntryOnDisk() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let file = SessionNameCacheFile(entries: [
            SessionNameCacheEntry(path: "/Users/test", name: "Home Stuff", lastUsedAt: Date(timeIntervalSince1970: 1_000)),
        ])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SessionNameCacheFile.prettyEncoder.encode(file).write(to: url)
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        let store = AppStateStore(nameCache: cache)

        let created = store.addSession(workingDirectory: "/Users/test")!

        #expect(AppStateStore.isDefaultSessionTitle(created.title))
    }

    @Test func isDefaultSessionTitleRecognizesPatterns() {
        #expect(AppStateStore.isDefaultSessionTitle("Session 1"))
        #expect(AppStateStore.isDefaultSessionTitle("Session 42"))
        #expect(!AppStateStore.isDefaultSessionTitle("Batty"))
        #expect(!AppStateStore.isDefaultSessionTitle("Session"))
        #expect(!AppStateStore.isDefaultSessionTitle("session 1"))
        #expect(!AppStateStore.isDefaultSessionTitle("Session 1 Copy"))
    }

    // MARK: - Per-variant cache directory (#0279)

    @Test func resolvedDirectoryNameIsProdsUnchangedLiteralForAProdBundleIdentifier() {
        #expect(SessionNameCache.resolvedDirectoryName(bundleIdentifier: "co.sstools.Batty") == SessionNameCache.defaultDirectoryName)
        #expect(SessionNameCache.defaultDirectoryName == "Batty")
    }

    @Test func resolvedDirectoryNameIsDistinctForABetaBundleIdentifier() {
        let betaDirectory = SessionNameCache.resolvedDirectoryName(bundleIdentifier: "co.sstools.Batty.beta")
        #expect(betaDirectory == "Batty Beta")
        #expect(betaDirectory != SessionNameCache.defaultDirectoryName)
    }

    @Test func resolvedDirectoryNameFallsBackToProdForAnUnrecognizedBundleIdentifier() {
        #expect(SessionNameCache.resolvedDirectoryName(bundleIdentifier: "com.example.SomeOtherApp") == SessionNameCache.defaultDirectoryName)
        #expect(SessionNameCache.resolvedDirectoryName(bundleIdentifier: nil) == SessionNameCache.defaultDirectoryName)
    }

    @Test func canonicalFileURLKeepsProdsPathByteIdenticalToTheNoMigrationGuarantee() throws {
        let prodURL = try SessionNameCache.canonicalFileURL(bundleIdentifier: "co.sstools.Batty")
        #expect(prodURL.path(percentEncoded: false).hasSuffix("/Library/Application Support/Batty/session-name-cache.json"))
    }

    @Test func canonicalFileURLDivergesForBetaSoTheTwoVariantsNeverShareAFile() throws {
        let prodURL = try SessionNameCache.canonicalFileURL(bundleIdentifier: "co.sstools.Batty")
        let betaURL = try SessionNameCache.canonicalFileURL(bundleIdentifier: "co.sstools.Batty.beta")
        #expect(betaURL.path(percentEncoded: false).hasSuffix("/Library/Application Support/Batty Beta/session-name-cache.json"))
        #expect(prodURL != betaURL)
    }
}

@MainActor
struct SessionNameCacheColorTests {
    private let widget = "/Users/test/Developer/Widget"

    private func makeTempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-name-cache-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func makeCache(_ url: URL, clock: @escaping () -> Date = Date.init) -> SessionNameCache {
        SessionNameCache(fileURL: url, debounce: .zero, clock: clock, homeDirectory: "/Users/test")
    }

    private func write(_ json: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private struct V1File: Decodable {
        struct Entry: Decodable { var path: String; var name: String; var lastUsedAt: Date }
        var version: Int
        var entries: [Entry]
    }

    @Test func loadsVersion1FileWithNamesIntact() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        try write("""
        {"version":1,"entries":[
          {"path":"/Users/test/Developer/Widget","name":"Widget","lastUsedAt":"2026-01-01T00:00:00Z"},
          {"path":"/Users/test/Developer/Gadget","name":"Gadget","lastUsedAt":"2026-01-02T00:00:00Z"}
        ]}
        """, to: url)
        let cache = makeCache(url)
        #expect(cache.lookup(path: widget) == "Widget")
        #expect(cache.lookup(path: "/Users/test/Developer/Gadget") == "Gadget")
    }

    @Test func roundTripsColorOnlyEntry() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordColor(path: widget, colorIndex: 7)
        cache.save()
        let fresh = makeCache(url)
        #expect(fresh.lookup(path: widget) == nil)
        #expect(fresh.rememberedColorIndex(forPath: widget) == 7)
    }

    @Test func colorOnlyEntryEncodesEmptyNameForOlderBuilds() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordColor(path: widget, colorIndex: 7)
        cache.save()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(V1File.self, from: Data(contentsOf: url))
        #expect(file.entries.count == 1)
        #expect(file.entries.first?.name == "")
    }

    @Test func recordNameKeepsColor() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordColor(path: widget, colorIndex: 7)
        cache.record(path: widget, name: "Widget")
        #expect(cache.hasRememberedColor(forPath: widget))
        #expect(cache.lookup(path: widget) == "Widget")
    }

    @Test func recordColorKeepsName() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.recordColor(path: widget, colorIndex: 7)
        #expect(cache.lookup(path: widget) == "Widget")
        #expect(cache.rememberedColorIndex(forPath: widget) == 7)
    }

    @Test func removeNameKeepsColorEntry() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.recordColor(path: widget, colorIndex: 7)
        cache.removeName(forPath: widget)
        #expect(cache.entryCount == 1)
        #expect(cache.lookup(path: widget) == nil)
        #expect(cache.hasRememberedColor(forPath: widget))
    }

    @Test func removeColorKeepsNameEntry() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.recordColor(path: widget, colorIndex: 7)
        cache.removeColor(forPath: widget)
        #expect(cache.entryCount == 1)
        #expect(!cache.hasRememberedColor(forPath: widget))
        #expect(cache.lookup(path: widget) == "Widget")
    }

    @Test func removingLastFieldDropsEntry() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.recordColor(path: widget, colorIndex: 7)
        cache.removeName(forPath: widget)
        cache.removeColor(forPath: widget)
        #expect(cache.entryCount == 0)
    }

    @Test func loadDropsOutOfRangeColorIndex() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        try write("""
        {"version":2,"entries":[
          {"path":"/Users/test/Developer/Widget","name":"Widget","colorIndex":42,"lastUsedAt":"2026-01-01T00:00:00Z"}
        ]}
        """, to: url)
        let cache = makeCache(url)
        #expect(!cache.hasRememberedColor(forPath: widget))
        #expect(cache.lookup(path: widget) == "Widget")
    }

    @Test func savedFileIsVersion2() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.save()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(V1File.self, from: Data(contentsOf: url))
        #expect(file.version == 2)
    }

    @Test func hasRememberedColorDoesNotTouchLastUsedAt() {
        let url = makeTempURL()
        defer { cleanup(url) }
        var now = Date(timeIntervalSince1970: 1_000)
        let cache = makeCache(url, clock: { now })
        cache.recordColor(path: widget, colorIndex: 7)
        let before = cache.snapshot().first?.lastUsedAt
        now = Date(timeIntervalSince1970: 2_000)
        #expect(cache.hasRememberedColor(forPath: widget))
        #expect(cache.snapshot().first?.lastUsedAt == before)
    }
}

@MainActor
struct SessionNameCacheSymbolTests {
    private let widget = "/Users/test/Developer/Widget"

    private func makeTempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-name-cache-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func makeCache(_ url: URL, clock: @escaping () -> Date = Date.init) -> SessionNameCache {
        SessionNameCache(fileURL: url, debounce: .zero, clock: clock, homeDirectory: "/Users/test")
    }

    @Test func recordSymbolKeepsNameAndColor() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget Work")
        cache.recordColor(path: widget, colorIndex: 7)
        cache.recordSymbol(path: widget, symbolName: "leaf.fill")
        let entry = cache.snapshot().first
        #expect(entry?.name == "Widget Work")
        #expect(entry?.colorIndex == 7)
        #expect(entry?.symbolName == "leaf.fill")
    }

    @Test func removeSymbolKeepsOtherFields() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget Work")
        cache.recordColor(path: widget, colorIndex: 7)
        cache.recordSymbol(path: widget, symbolName: "leaf.fill")
        cache.removeSymbol(forPath: widget)
        let entry = cache.snapshot().first
        #expect(entry?.name == "Widget Work")
        #expect(entry?.colorIndex == 7)
        #expect(entry?.symbolName == nil)
    }

    @Test func removingLastFieldDropsEntry() throws {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordSymbol(path: widget, symbolName: "leaf.fill")
        try #require(cache.entryCount == 1)
        cache.removeSymbol(forPath: widget)
        #expect(cache.entryCount == 0)
    }

    @Test func roundTripsSymbolOnlyEntry() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordSymbol(path: widget, symbolName: "leaf.fill")
        cache.save()
        let reloaded = makeCache(url)
        #expect(reloaded.rememberedSymbolName(forPath: widget) == "leaf.fill")
        #expect(reloaded.lookup(path: widget) == nil)
    }

    @Test func homeNeverRecordsSymbol() {
        let url = makeTempURL()
        defer { cleanup(url) }
        let cache = makeCache(url)
        cache.recordSymbol(path: "/Users/test", symbolName: "leaf.fill")
        #expect(cache.snapshot().isEmpty)
    }

    @Test func hasRememberedSymbolDoesNotTouchLastUsedAt() {
        let url = makeTempURL()
        defer { cleanup(url) }
        var now = Date(timeIntervalSince1970: 1_000)
        let cache = makeCache(url, clock: { now })
        cache.recordSymbol(path: widget, symbolName: "leaf.fill")
        let before = cache.snapshot().first?.lastUsedAt
        now = Date(timeIntervalSince1970: 2_000)
        #expect(cache.hasRememberedSymbol(forPath: widget))
        #expect(cache.snapshot().first?.lastUsedAt == before)
    }

    @Test func nilMeansNoFile() {
        let path = "/Users/test/Developer/NoFile-\(UUID().uuidString)"
        let cache = SessionNameCache(fileURL: nil, debounce: .zero)
        cache.record(path: path, name: "NoFile")
        cache.save()
        #expect(cache.url == nil)
        #expect(cache.lookup(path: path) == "NoFile")
        #expect(SessionNameCache(fileURL: nil).entryCount == 0)
        #expect(SessionNameCache().entryCount == 0)
    }

    @Test func aDefaultAppStateStoreHasNoNameFile() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(preferences: testDefaults.defaults)
        store.nameCache.record(path: "/Users/test/Developer/DefaultStore", name: "Default store")
        store.nameCache.save()
        #expect(store.nameCache.url == nil)
        #expect(AppStateStore(preferences: testDefaults.defaults).nameCache.entryCount == 0)
    }
}

/// When the cache writes, and what it keeps of a file it couldn't load
/// (#1065). The delay is an hour, so only `save()` writes.
@MainActor
struct SessionNameCacheSaveTests {
    private let widget = "/Users/test/Developer/Widget"
    private let gadget = "/Users/test/Developer/Gadget"
    private let damaged = Data("{".utf8)

    private func makeTempURL() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-name-cache-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func makeCache(
        _ url: URL,
        fileManager: FileManager = .default,
        readFile: @escaping @MainActor (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) -> SessionNameCache {
        SessionNameCache(fileURL: url, fileManager: fileManager, debounce: .seconds(3600), homeDirectory: "/Users/test", readFile: readFile)
    }

    private func bytes(_ entries: [SessionNameCacheEntry]) throws -> Data {
        try SessionNameCacheFile.prettyEncoder.encode(SessionNameCacheFile(entries: entries))
    }

    private func entry(_ path: String, _ name: String) -> SessionNameCacheEntry {
        SessionNameCacheEntry(path: path, name: name, lastUsedAt: Date(timeIntervalSince1970: 1_000))
    }

    private func files(beside url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted()
    }

    private func setMode(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func backup(_ url: URL) -> URL { url.appendingPathExtension("bak") }

    @Test func saveWithNoChangeLeavesTheFileUntouched() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        // Differs from what the cache would write, as the home entry is dropped at load.
        let original = try bytes([entry(widget, "Widget"), entry("/Users/test", "Home")])
        try original.write(to: url)
        let old = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        let cache = makeCache(url)
        try #require(cache.entryCount == 1)
        cache.save()
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == old)
    }

    @Test func saveAfterAChangeWritesOnce() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let fm = RecordingFileManager()
        let cache = makeCache(url, fileManager: fm)
        cache.record(path: widget, name: "Widget")
        cache.save()
        cache.save()
        #expect(fm.calls == ["move"])
        #expect(makeCache(url).lookup(path: widget) == "Widget")
    }

    @Test func aLookupCountsAsAChange() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try bytes([entry(widget, "Widget")]).write(to: url)
        let fm = RecordingFileManager()
        let cache = makeCache(url, fileManager: fm)
        #expect(cache.lookup(path: widget) == "Widget")
        cache.save()
        #expect(fm.calls == ["replace"])
        let stored = try #require(makeCache(url).snapshot().first)
        #expect(stored.lastUsedAt > Date(timeIntervalSince1970: 1_000))
    }

    @Test func noFileAndNoChangeCreatesNoFile() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        makeCache(url).save()
        #expect(try files(beside: url).isEmpty)
    }

    @Test func damagedFileIsUntouchedWhenNothingChanged() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try damaged.write(to: url)
        makeCache(url).save()
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try files(beside: url) == ["session-name-cache.json"])
    }

    @Test func damagedFileIsKeptAsABackupBeforeTheFirstSave() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try damaged.write(to: url)
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.save()
        cache.record(path: gadget, name: "Gadget")
        cache.save()
        #expect(try Data(contentsOf: backup(url)) == damaged)
        #expect(try files(beside: url) == ["session-name-cache.json", "session-name-cache.json.bak"])
        let reloaded = makeCache(url)
        #expect(reloaded.lookup(path: widget) == "Widget")
        #expect(reloaded.lookup(path: gadget) == "Gadget")
    }

    @Test func aDamagedFileThatIsGoneDoesNotBlockSaving() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try damaged.write(to: url)
        let cache = makeCache(url)
        try FileManager.default.removeItem(at: url)
        cache.record(path: widget, name: "Widget")
        cache.save()
        #expect(try files(beside: url) == ["session-name-cache.json"])
        #expect(makeCache(url).lookup(path: widget) == "Widget")
    }

    @Test func unreadableFileIsUntouchedWhenNothingChanged() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let original = try bytes([entry(widget, "Widget")])
        try original.write(to: url)
        try setMode(0o000, url)
        let cache = makeCache(url)
        try #require(cache.entryCount == 0)
        cache.save()
        #expect(try files(beside: url) == ["session-name-cache.json"])
        try setMode(0o600, url)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func unreadableFileIsKeptAsABackupBeforeTheFirstSave() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let original = try bytes([entry(widget, "Widget")])
        try original.write(to: url)
        try setMode(0o000, url)
        let cache = makeCache(url)
        try #require(cache.entryCount == 0)
        cache.record(path: gadget, name: "Gadget")
        cache.save()
        try setMode(0o600, backup(url))
        #expect(try Data(contentsOf: backup(url)) == original)
        #expect(makeCache(url).snapshot().map(\.path) == [gadget])
    }

    @Test func aFileThatCanBeReadAgainIsMergedNotBackedUp() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let other = "/Users/test/Developer/Other"
        var stored = entry(widget, "Widget")
        stored.symbolName = "leaf.fill"
        try bytes([stored, entry(gadget, "Old Gadget")]).write(to: url)
        let gate = ProjectFileReadGate()
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EMFILE)
        let cache = makeCache(url, readFile: gate.read)
        try #require(cache.entryCount == 0)
        gate.failure = nil

        cache.recordColor(path: widget, colorIndex: 7)
        cache.record(path: gadget, name: "Gadget")
        cache.recordColor(path: other, colorIndex: 3)
        cache.save()

        #expect(try files(beside: url) == ["session-name-cache.json"])
        let byPath = Dictionary(uniqueKeysWithValues: makeCache(url).snapshot().map { ($0.path, $0) })
        #expect(byPath.count == 3)
        #expect(byPath[widget]?.name == "Widget")
        #expect(byPath[widget]?.symbolName == "leaf.fill")
        #expect(byPath[widget]?.colorIndex == 7)
        #expect(try #require(byPath[widget]).lastUsedAt > stored.lastUsedAt)
        #expect(byPath[gadget]?.name == "Gadget")
        #expect(byPath[other]?.colorIndex == 3)
    }

    @Test func aReadErrorIsNotTakenForAMissingFile() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let original = try bytes([entry(widget, "Widget")])
        try original.write(to: url)
        let gate = ProjectFileReadGate()
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EACCES)
        let cache = makeCache(url, readFile: gate.read)
        cache.record(path: gadget, name: "Gadget")
        cache.save()
        #expect(gate.reads == 2)
        #expect(try Data(contentsOf: backup(url)) == original)
    }

    @Test func anEarlierBackupIsNeverReplaced() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let earlier = Data("earlier".utf8)
        try earlier.write(to: backup(url))
        try damaged.write(to: url)
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.save()
        #expect(try Data(contentsOf: backup(url)) == earlier)
        #expect(try files(beside: url) == ["session-name-cache.json", "session-name-cache.json.bak", "session-name-cache.json.bak-2"])
        #expect(try Data(contentsOf: url.appendingPathExtension("bak-2")) == damaged)
    }

    @Test func aDamagedFileBehindASymlinkIsBackedUpAndTheLinkStays() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let real = url.deletingLastPathComponent().appendingPathComponent("dotfiles/names.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try damaged.write(to: real)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
        let cache = makeCache(url)
        cache.record(path: widget, name: "Widget")
        cache.save()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == real.path)
        #expect(try Data(contentsOf: backup(real)) == damaged)
        #expect(makeCache(real).lookup(path: widget) == "Widget")
        #expect(try files(beside: url) == ["dotfiles", "session-name-cache.json"])
    }

    @Test func aBackupMadeAtTheSameMomentIsNotReplaced() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try damaged.write(to: url)
        let cache = makeCache(url, fileManager: RivalFileManager(writing: "rival"))
        cache.record(path: widget, name: "Widget")
        cache.save()
        #expect(try Data(contentsOf: backup(url)) == Data("rival".utf8))
        #expect(try Data(contentsOf: url.appendingPathExtension("bak-2")) == damaged)
        #expect(makeCache(url).lookup(path: widget) == "Widget")
    }

    @Test func aFailedBackupWritesNothingAndKeepsTheChange() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        try damaged.write(to: url)
        let fm = RecordingFileManager()
        fm.failMove = true
        let cache = makeCache(url, fileManager: fm)
        cache.record(path: widget, name: "Widget")
        cache.save()
        #expect(fm.calls == ["move"])
        #expect(try Data(contentsOf: url) == damaged)
        #expect(try files(beside: url) == ["session-name-cache.json"])
        #expect(cache.snapshot().map(\.name) == ["Widget"])

        fm.failMove = false
        cache.save()
        #expect(try Data(contentsOf: backup(url)) == damaged)
        #expect(makeCache(url).lookup(path: widget) == "Widget")
    }

    @Test func aFailedWriteIsRetriedByTheNextSave() throws {
        let url = try makeTempURL()
        defer { cleanup(url) }
        let original = try bytes([entry(widget, "Widget")])
        try original.write(to: url)
        let fm = RecordingFileManager()
        fm.failReplace = true
        let cache = makeCache(url, fileManager: fm)
        cache.record(path: gadget, name: "Gadget")
        cache.save()
        #expect(try Data(contentsOf: url) == original)
        fm.failReplace = false
        cache.save()
        #expect(makeCache(url).lookup(path: gadget) == "Gadget")
    }
}
