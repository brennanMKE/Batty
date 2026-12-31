// RemoteFolderPrefillTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import Testing

@MainActor
struct RemoteFolderPrefillTests {
    private let home = "/Users/me"

    private func folder(_ path: String?) -> String {
        RemoteFolderPrefill.folder(forLocalPath: path, home: home)
    }

    @Test func nilOrEmptyPathIsEmpty() {
        #expect(folder(nil) == "")
        #expect(folder("") == "")
        #expect(folder("  \n") == "")
    }

    @Test func homeItselfIsTilde() {
        #expect(folder("/Users/me") == "~")
    }

    @Test func homeWithTrailingSlashIsTilde() {
        #expect(folder("/Users/me/") == "~")
        #expect(RemoteFolderPrefill.folder(forLocalPath: "/Users/me", home: "/Users/me/") == "~")
    }

    @Test func pathUnderHomeIsTildeRelative() {
        #expect(folder("/Users/me/Developer/x") == "~/Developer/x")
    }

    @Test func trailingSlashIsDropped() {
        #expect(folder("/Users/me/Developer/x/") == "~/Developer/x")
        #expect(folder("/opt/src/") == "/opt/src")
    }

    @Test func siblingSharingHomePrefixStaysAbsolute() {
        #expect(folder("/Users/me2/x") == "/Users/me2/x")
    }

    @Test func pathOutsideHomeStaysAbsolute() {
        #expect(folder("/opt/src") == "/opt/src")
        #expect(folder("/") == "/")
    }

    @Test func tildePathIsUnchanged() {
        #expect(folder("~") == "~")
        #expect(folder("~/src") == "~/src")
    }

    @Test func neverExpandsTilde() {
        for path in ["~", "~/a", "/Users/me", "/Users/me/a", "/tmp"] {
            #expect(!folder(path).hasPrefix(home), "\(path)")
        }
    }

    @Test func localTabUsesItsDirectory() {
        let tab = TabRuntime(workingDirectory: NSHomeDirectory() + "/Developer/x", hostBridgeFactory: .disabled)
        #expect(RemoteFolderPrefill.folder(for: tab) == "~/Developer/x")
    }

    @Test func remoteTabUsesItsServerPathVerbatim() throws {
        let pane = PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
        let spec = RemoteTabSpec(
            server: RemoteServerRef(pin: "aa11", name: "gordon"),
            request: .attach(terminalID: "t1", role: .controller),
            channel: FakeRemoteChannel(),
            clock: TestClock()
        )
        let tab = try #require(pane.addRemoteTab(spec))
        #expect(RemoteFolderPrefill.folder(for: tab, home: home) == "")
        tab.workingDirectory = "/Users/me/src"
        #expect(RemoteFolderPrefill.folder(for: tab, home: home) == "/Users/me/src")
    }

    @Test func nilTabIsEmpty() {
        #expect(RemoteFolderPrefill.folder(for: nil) == "")
    }
}
