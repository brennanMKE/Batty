// HyperlinkOpenerRemoteTests.swift

@testable import BattyKit
import Foundation
import Testing

final class FakeURLOpener: URLOpening {
    var opened: [URL] = []
    var result = true

    func open(_ url: URL) -> Bool {
        opened.append(url)
        return result
    }
}

struct HyperlinkOpenerRemoteTests {
    @Test func openRemoteLinkOpensHttpsThroughTheOpener() {
        let opener = FakeURLOpener()
        let url = URL(string: "https://example.com")!
        #expect(HyperlinkOpener.openRemoteLink(url, workspace: opener))
        #expect(opener.opened == [url])
    }

    @Test func openRemoteLinkRefusesFileWithoutCallingTheOpener() {
        let opener = FakeURLOpener()
        #expect(!HyperlinkOpener.openRemoteLink(URL(fileURLWithPath: "/etc/hosts"), workspace: opener))
        #expect(opener.opened.isEmpty)
    }

    @Test func openRemoteLinkReportsTheOpenersFailure() {
        let opener = FakeURLOpener()
        opener.result = false
        #expect(!HyperlinkOpener.openRemoteLink(URL(string: "https://example.com")!, workspace: opener))
        #expect(opener.opened.count == 1)
    }
}
