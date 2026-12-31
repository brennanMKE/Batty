// UserDataFoldersTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport

/// The tests that use a real variant's identifier compare paths only; none
/// builds a store on them.
@MainActor
struct UserDataFoldersTests {
    private static let prod = "co.sstools.Batty"
    private static let beta = "co.sstools.Batty.beta"
    nonisolated private static let decoyHome = ProcessInfo.processInfo.environment["BATTY_TEST_DECOY_HOME"]

    @Test func thisTestProcessIsNotBatty() {
        let standIn = UserDataFolders.standInRoot.path
        #expect(!UserDataFolders.isBatty())
        #expect(UserDataFolders.applicationSupport()?.path == standIn + "/Library/Application Support")
        #expect(UserDataFolders.caches().path == standIn + "/Library/Caches")
        #expect(UserDataFolders.home().path == standIn)
        #expect(!standIn.hasPrefix(NSHomeDirectory() + "/Library/"))
    }

    /// Run with a decoy home first: when this is skipped or fails, the decoy
    /// isn't protecting anything.
    @Test(.enabled(if: decoyHome != nil, "set BATTY_TEST_DECOY_HOME and CFFIXED_USER_HOME"))
    func decoyHomeIsHonored() throws {
        // Foundation spells `/private/tmp` as `/tmp`.
        let decoy = (try #require(Self.decoyHome) as NSString).standardizingPath
        #expect(NSHomeDirectory() == decoy)
        #expect(UserDataFolders.applicationSupport(processBundleIdentifier: Self.prod)?.path == decoy + "/Library/Application Support")
        #expect(UserDataFolders.caches(processBundleIdentifier: Self.prod).path == decoy + "/Library/Caches")
    }

    @Test func bothVariantsGetTheRealFolders() {
        let fileManager = FileManager.default
        for identifier in [Self.prod, Self.beta] {
            #expect(UserDataFolders.isBatty(bundleIdentifier: identifier))
            #expect(UserDataFolders.applicationSupport(processBundleIdentifier: identifier) == fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            #expect(UserDataFolders.caches(processBundleIdentifier: identifier) == fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first)
            #expect(UserDataFolders.home(processBundleIdentifier: identifier) == fileManager.homeDirectoryForCurrentUser)
        }
    }

    /// Every path the shipped apps use, spelled out: a change here loses the
    /// user's data.
    @Test(arguments: [("co.sstools.Batty", "Batty"), ("co.sstools.Batty.beta", "Batty Beta")])
    func theShippedAppsPathsAreUnchanged(identifier: String, name: String) throws {
        let home = NSHomeDirectory()
        let support = "\(home)/Library/Application Support/\(name)"
        let caches = "\(home)/Library/Caches/\(identifier)"
        let projects = try ProjectStore.canonicalFileURL(bundleIdentifier: identifier, processBundleIdentifier: identifier)

        #expect(try SessionNameCache.canonicalFileURL(bundleIdentifier: identifier, processBundleIdentifier: identifier).path == "\(support)/session-name-cache.json")
        #expect(projects.path == "\(support)/projects.json")
        #expect(HostLayoutFile.standardURL(bundleIdentifier: identifier, processBundleIdentifier: identifier)?.path == "\(support)/terminal-layout.json")
        #expect(BellCaptureWriter.defaultDirectory(bundleIdentifier: identifier, processBundleIdentifier: identifier)?.path == support)
        #expect(TerminalBackgroundImageImporter.appWideDirectory(processBundleIdentifier: identifier).path == "\(support)/TerminalBackgrounds")
        #expect(ProjectBackgroundLibrary.directory(forProjectsFile: projects).path == "\(support)/ProjectBackgrounds")
        #expect(BackgroundImageLibrary.directory(forProjectsFile: projects).path == "\(support)/BackgroundImages")
        #expect(TabImageIdentity(projectsFile: projects).hostedDirectory.path == "\(support)/BackgroundImages/Hosted")
        #expect(TabImageIdentity(projectsFile: projects).downloadedDirectory.path == "\(support)/BackgroundImages/Downloaded")
        #expect(TerminalBackgroundImageImporter.defaultDirectory(processBundleIdentifier: identifier).path == "\(caches)/TerminalBackgrounds/\(ProcessInfo.processInfo.processIdentifier)")
        #expect(BackgroundCatalogCache.defaultRoot(processBundleIdentifier: identifier).path == "\(caches)/BackgroundCatalogs")
        #expect(ICloudDriveImageFolder.defaultCloudDrive(processBundleIdentifier: identifier).path == "\(home)/Library/Mobile Documents/com~apple~CloudDocs")
    }

    @Test(arguments: [nil, "com.apple.dt.xctest.tool", "co.sstools.Batty.other", ""])
    func unknownAndMissingBundleIdentifiersGetTheStandIn(identifier: String?) {
        let standIn = UserDataFolders.standInRoot.path
        #expect(!UserDataFolders.isBatty(bundleIdentifier: identifier))
        #expect(UserDataFolders.applicationSupport(processBundleIdentifier: identifier)?.path == standIn + "/Library/Application Support")
        #expect(UserDataFolders.caches(processBundleIdentifier: identifier).path == standIn + "/Library/Caches")
        #expect(UserDataFolders.home(processBundleIdentifier: identifier).path == standIn)
    }

    @Test func everyDefaultLocationIsInTheStandIn() throws {
        var locations: [URL?] = [
            TerminalBackgroundImageImporter.appWideDirectory(),
            TerminalBackgroundImageImporter.defaultDirectory(),
            BackgroundCatalogCache.defaultRoot(),
            ICloudDriveImageFolder.defaultCloudDrive(),
            ProjectBackgroundLibrary.directory(forProjectsFile: nil),
            BackgroundImageLibrary.directory(forProjectsFile: nil),
            TabImageIdentity(projectsFile: nil).hostedDirectory,
            AgentIntegrationModel.liveInstaller().homeDirectory,
        ]
        for identifier in [nil, Self.prod, Self.beta] {
            locations.append(try SessionNameCache.canonicalFileURL(bundleIdentifier: identifier))
            locations.append(try ProjectStore.canonicalFileURL(bundleIdentifier: identifier))
            locations.append(HostLayoutFile.standard(bundleIdentifier: identifier)?.url)
            locations.append(HostRestart.outcomeURL(bundleIdentifier: identifier))
            locations.append(BellCaptureWriter.defaultDirectory(bundleIdentifier: identifier))
        }
        let standIn = UserDataFolders.standInRoot.path
        for location in locations {
            let path = try #require(location).path
            #expect(path == standIn || path.hasPrefix(standIn + "/"), "\(path)")
            #expect(UserDataFolders.violation(url: URL(fileURLWithPath: path), isBatty: false, realRoots: UserDataFolders.realRoots) == nil)
        }
    }

    @Test func theCheckCoversEveryRealLocation() throws {
        for identifier in [Self.prod, Self.beta] {
            let locations = [
                try SessionNameCache.canonicalFileURL(bundleIdentifier: identifier, processBundleIdentifier: identifier),
                try ProjectStore.canonicalFileURL(bundleIdentifier: identifier, processBundleIdentifier: identifier),
                TerminalBackgroundImageImporter.defaultDirectory(processBundleIdentifier: identifier),
                BackgroundCatalogCache.defaultRoot(processBundleIdentifier: identifier),
                ICloudDriveImageFolder.defaultCloudDrive(processBundleIdentifier: identifier)
                    .appendingPathComponent(SessionNameCache.resolvedDirectoryName(bundleIdentifier: identifier)),
            ]
            for location in locations {
                #expect(UserDataFolders.violation(url: location, isBatty: false, realRoots: UserDataFolders.realRoots) != nil, "\(location.path)")
            }
        }
    }

    // MARK: - The check, on made-up roots

    private func makeRoots() throws -> (base: URL, roots: [URL]) {
        let base = TestTemporaryDirectory.directory("user-data-folders")
        let root = base.appendingPathComponent("Support/Batty", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: root)
        return (base, [root])
    }

    @Test(arguments: [
        "Support/Batty",
        "Support/Batty/session-name-cache.json",
        "Support/Batty/not/there/yet.json",
        "Support/Other/../Batty/projects.json",
        "support/batty/projects.json",
        "link/projects.json",
        "link/not/../there.json",
    ])
    func violationNamesARealFolder(path: String) throws {
        let (base, roots) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = URL(fileURLWithPath: base.path + "/" + path)
        let message = try #require(UserDataFolders.violation(url: url, isBatty: false, realRoots: roots))
        #expect(message.contains(url.path))
        #expect(message.contains(roots[0].path))
    }

    @Test func violationIgnoresBattyAndOtherFolders() throws {
        let (base, roots) = try makeRoots()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(UserDataFolders.violation(url: roots[0].appendingPathComponent("projects.json"), isBatty: true, realRoots: roots) == nil)
        for path in ["Support/Batty Notes/projects.json", "Support/Batty/../Other/projects.json", "Support/projects.json", "Other/Support/Batty/projects.json"] {
            let url = URL(fileURLWithPath: base.path + "/" + path)
            #expect(UserDataFolders.violation(url: url, isBatty: false, realRoots: roots) == nil, "\(path)")
        }
    }
}
