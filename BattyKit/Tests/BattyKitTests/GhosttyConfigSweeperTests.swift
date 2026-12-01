// GhosttyConfigSweeperTests.swift

import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit

@MainActor
final class GhosttyConfigSweeperTests {
    private let directory = TestTemporaryDirectory.directory("GhosttyConfigSweeperTests")
    private let own = "co.sstools.Batty.beta"
    private let cutoff = Date(timeIntervalSince1970: 1_800_000_000)

    deinit { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    private func write(
        _ name: String = "ghostty-config-\(UUID().uuidString).conf",
        in folder: URL? = nil,
        bundleID: String?,
        modified: Date
    ) throws -> URL {
        let url = (folder ?? directory).appendingPathComponent(name)
        var lines = ["font-size = 13", "env = BATTY_TAB_ID=\(UUID().uuidString)"]
        if let bundleID { lines.append("env = BATTY_BUNDLE_ID=\(bundleID)") }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private var before: Date { cutoff.addingTimeInterval(-60) }

    @Test func removesOwnStaleConfig() throws {
        let url = try write(bundleID: own, modified: before)
        #expect(GhosttyConfigSweeper.sweep(directory: directory, bundleID: own, cutoff: cutoff) == 1)
        #expect(!exists(url))
    }

    @Test func sweepsTheManagedConfigDirectory() throws {
        let folders = GhosttyConfigSweeper.directories(temporaryDirectory: directory, bundleID: own)
        let managed = try #require(folders.last)
        #expect(managed == directory.appendingPathComponent(own, isDirectory: true))
        try FileManager.default.createDirectory(at: managed, withIntermediateDirectories: true)
        let stale = try write(in: managed, bundleID: own, modified: before)
        let fresh = try write(in: managed, bundleID: own, modified: cutoff.addingTimeInterval(60))
        let unmarked = try write(in: managed, bundleID: nil, modified: before)
        let rootStale = try write(bundleID: own, modified: before)
        let removed = folders.reduce(0) { $0 + GhosttyConfigSweeper.sweep(directory: $1, bundleID: own, cutoff: cutoff) }
        #expect(removed == 2)
        #expect(!exists(stale))
        #expect(!exists(rootStale))
        #expect(exists(fresh))
        #expect(exists(unmarked))
    }

    @Test func keepsAFileNewerThanTheCutoff() throws {
        let url = try write(bundleID: own, modified: cutoff.addingTimeInterval(60))
        #expect(GhosttyConfigSweeper.sweep(directory: directory, bundleID: own, cutoff: cutoff) == 0)
        #expect(exists(url))
    }

    @Test func keepsAnotherBundlesConfig() throws {
        let prod = try write(bundleID: "co.sstools.Batty", modified: before)
        let xctest = try write(bundleID: "com.apple.dt.xctest.tool", modified: before)
        #expect(GhosttyConfigSweeper.sweep(directory: directory, bundleID: own, cutoff: cutoff) == 0)
        #expect(exists(prod))
        #expect(exists(xctest))
    }

    @Test func keepsAConfigWithNoBundleID() throws {
        let url = try write(bundleID: nil, modified: before)
        #expect(GhosttyConfigSweeper.sweep(directory: directory, bundleID: own, cutoff: cutoff) == 0)
        #expect(exists(url))
    }

    @Test func keepsNonMatchingNames() throws {
        let short = try write("ghostty-config-x.conf", bundleID: own, modified: before)
        let other = try write("ghostty-paste-\(UUID().uuidString).conf", bundleID: own, modified: before)
        let folder = directory.appendingPathComponent("ghostty-config-\(UUID().uuidString).conf", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: folder.path)
        #expect(GhosttyConfigSweeper.sweep(directory: directory, bundleID: own, cutoff: cutoff) == 0)
        #expect(exists(short))
        #expect(exists(other))
        #expect(exists(folder))
    }

    @Test func processStartDateIsInThePast() throws {
        let start = try #require(GhosttyConfigSweeper.processStartDate())
        #expect(start <= Date())
    }

    /// The sweep may delete a file a live controller of another process
    /// still owns; this proves the controller never needs it again.
    @Test func aDeletedManagedConfigDoesNotBreakReconfigure() throws {
        let testDefaults = TestDefaults()
        let store = AppStateStore(preferences: testDefaults.defaults)
        let tab = try #require(store.windows.first?.sessions.first?.tree.allPanes.first?.tabs.first)
        let temp = TerminalController.managedConfigDirectory
        let marker = "env = BATTY_TAB_ID=\(tab.id.uuidString)"
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.path)
            .filter { GhosttyConfigSweeper.isConfigName($0) }
        let file = try #require(names.map { temp.appendingPathComponent($0) }.first { url in
            (try? String(contentsOf: url, encoding: .utf8))?.contains(marker) == true
        })
        try FileManager.default.removeItem(at: file)

        testDefaults.defaults.set(21.0, forKey: SettingsPreference.fontSizeKey)
        store.applyAppearanceToAllSurfaces()

        #expect(tab.terminal.controller.lastConfigurationIssue == nil)
        #expect(tab.terminal.renderedConfig.contains("font-size = 21"))
    }
}
