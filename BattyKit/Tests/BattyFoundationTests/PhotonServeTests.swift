// PhotonServeTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyServe

struct PhotonExecutableLocatorTests {
    private func locate(_ executables: Set<String>, path: String? = "/a/bin:/b/bin") -> String? {
        PhotonExecutableLocator.locate(searchPath: path, home: "/fake/home", isExecutable: { executables.contains($0) })?.path
    }

    @Test func findsPhotonOnSearchPathFirst() {
        #expect(locate(["/b/bin/photon", "/usr/local/bin/photon"]) == "/b/bin/photon")
    }

    @Test func fallsBackToUsrLocalBin() {
        #expect(locate(["/usr/local/bin/photon", "/fake/home/.local/bin/photon"]) == "/usr/local/bin/photon")
    }

    @Test func fallsBackToHomeDotLocalBin() {
        #expect(locate(["/fake/home/.local/bin/photon", "/opt/homebrew/bin/photon"]) == "/fake/home/.local/bin/photon")
    }

    @Test func checksOptHomebrewLast() {
        #expect(locate(["/opt/homebrew/bin/photon"]) == "/opt/homebrew/bin/photon")
        #expect(PhotonExecutableLocator.candidates(searchPath: nil, home: "/fake/home").last == "/opt/homebrew/bin/photon")
    }

    @Test func reportsAbsentWhenNoCandidateIsExecutable() {
        #expect(locate([]) == nil)
        #expect(locate([], path: nil) == nil)
    }

    @Test func ignoresEmptyPathEntriesAndDuplicates() {
        let candidates = PhotonExecutableLocator.candidates(searchPath: ":/usr/local/bin::/a:/a", home: "/fake/home")
        #expect(candidates == ["/usr/local/bin/photon", "/a/photon", "/fake/home/.local/bin/photon", "/opt/homebrew/bin/photon"])
    }

    @Test func acceptsOnlyAnExecutableNamedPhoton() {
        #expect(locate(["/a/bin/SwiftWebServer"]) == nil)
    }
}

@MainActor
struct PhotonServeCommandTests {
    @Test func argumentsAreExactlyServeRootHostAndPort() {
        let args = PhotonServeCommand.arguments(photon: URL(fileURLWithPath: "/usr/local/bin/photon"), root: "/Users/x/site", port: 52144)
        #expect(args == ["/usr/local/bin/photon", "serve", "/Users/x/site", "--host", "127.0.0.1", "--port", "52144"])
    }

    @Test func commandLineQuotesPathsWithSpacesAndQuotes() {
        let line = PhotonServeCommand.commandLine(photon: URL(fileURLWithPath: "/opt/my tools/photon"), root: "/tmp/it's here", port: 8080)
        #expect(line == "'/opt/my tools/photon' 'serve' '/tmp/it'\\''s here' '--host' '127.0.0.1' '--port' '8080'")
    }
}

struct PhotonInstallTests {
    @Test func installCommandIsTheDocumentedDefault() {
        #expect(PhotonInstall.command == "curl -fsSL https://photon-http.sstools.co/install.sh | bash")
    }

    @Test func notInstalledMessageNamesTheInstallCommandAndGettingStarted() {
        #expect(PhotonInstall.notInstalledMessage.contains(PhotonInstall.command))
        #expect(PhotonInstall.notInstalledMessage.contains(PhotonInstall.gettingStartedURL.absoluteString))
        #expect(PhotonInstall.notInstalledMessage.contains("isn't installed"))
    }
}

struct LoopbackPortPickerTests {
    /// Another program can take the picked port before this binds it, so
    /// `EADDRINUSE` gets another pick. A picker that keeps its socket open
    /// fails every try.
    @Test nonisolated func pickReturnsANonZeroPortThatCanBeBound() throws {
        var taken: [UInt16] = []
        for _ in 0..<5 {
            let port = try #require(LoopbackPortPicker.pick())
            #expect(port > 0)
            let descriptor = try #require(LoopbackBind.socket(type: SOCK_STREAM))
            defer { close(descriptor) }
            let error = LoopbackBind.bind(descriptor, port: port)
            if error == 0 { return }
            try #require(error == EADDRINUSE, "bind to \(port) failed: errno \(error)")
            taken.append(port)
        }
        Issue.record("every picked port was in use: \(taken)")
    }
}

struct StopBoundsPhotonTests {
    @Test func photonInterruptBoundExceedsTheTenSecondDrain() {
        #expect(StopBounds.photonServe.interrupt > .seconds(10))
    }
}
