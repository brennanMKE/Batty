// RemoteTabFileLinkTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import Foundation
import GhosttyTerminal
import Testing

/// ⌘-click in a remote Tab: web links open on this Mac, paths are only copied.
@MainActor
struct RemoteTabFileLinkTests {
    private let clock = TestClock()
    private let testDefaults = TestDefaults()
    private let opener = FakeURLOpener()

    private final class Record {
        var copied: [String] = []
        var announced: [String] = []
    }

    private let record = Record()

    private func capture(_ model: RemoteTabModel) {
        let record = record
        model.copyPath = { record.copied.append($0) }
        model.announceNotice = { record.announced.append($0) }
    }

    private func makeModel() -> RemoteTabModel {
        let model = RemoteTabModel(server: RemoteServerRef(pin: "aa", name: "gordon"), clock: clock,
                                   defaults: testDefaults.defaults, linkOpener: opener)
        capture(model)
        return model
    }

    private func classify(_ text: String, _ kind: TerminalOpenURLKind = .unknown) -> RemoteTabLink {
        RemoteTabLink.remoteTabLink(text, kind: kind)
    }

    // MARK: Classification

    @Test(arguments: [
        ("file:///tmp/a%20b.txt#L12", "/tmp/a b.txt"),
        ("file:///tmp/a.txt?x=1", "/tmp/a.txt"),
        ("FILE:///tmp/a", "/tmp/a"),
        ("file://yoyo/tmp/a", "/tmp/a"),
        ("file://localhost/tmp/a", "/tmp/a"),
    ])
    func fileLinksCopyTheDecodedPath(text: String, path: String) {
        #expect(classify(text) == .copyPath(path))
        #expect(classify(text, .osc8) == .copyPath(path))
    }

    @Test(arguments: ["/etc/hosts", "~/a.txt", "./a b.txt", "src/m.swift:12", "/tmp/a#b", "/tmp/a?b", "/tmp/100%"])
    func barePathsAreCopiedAsPrinted(text: String) {
        #expect(classify(text) == .copyPath(text))
        #expect(classify(text, .osc8) == .copyPath(text))
    }

    @Test(arguments: ["http://example.com/a", "HTTPS://example.com/a", "mailto:a@example.com", "ftp://example.com/a"])
    func webMailAndFtpLinksStillOpen(text: String) throws {
        let url = try #require(URL(string: text))
        #expect(classify(text) == .open(url))
        #expect(classify(text, .osc8) == .open(url))
    }

    @Test(arguments: ["http://[bad", "http://a:b:c/", "http://exa mple.com/", "https://[bad/a"])
    func webLinksThatDoNotParseAreRefused(text: String) {
        #expect(URL(string: text) == nil)
        #expect(classify(text) == .refuse)
        #expect(classify(text, .osc8) == .refuse)
    }

    @Test(arguments: ["http:/localhost/", "http:localhost:3000", "http:///a", "https:/example.com/", "ftp:/localhost/a"])
    func linkWithoutAHostIsRefused(text: String) {
        #expect(classify(text) == .refuse)
        #expect(classify(text, .osc8) == .refuse)
    }

    @Test(arguments: [
        "file:///tmp/x%0Arm", "file:///tmp/x%00", "file:///tmp/x%1B", "file:///tmp/x%7F", "file:///tmp/x%C2%85",
        "file:///tmp/x%E2%80%A8", "file:///tmp/x%E2%80%AE", "file:///tmp/x%E2%81%A6",
        "file:///tmp/x%E2%80%8E", "file:///tmp/x%E2%80%8F", "file:///tmp/x%D8%9C",
        "/tmp/x\nrm", "/tmp/x\r\nrm", "/tmp/x\u{0}", "/tmp/x\u{1B}", "/tmp/x\u{7F}", "/tmp/x\u{85}",
        "/tmp/x\u{2028}", "/tmp/x\u{2029}", "/tmp/x\u{202E}", "/tmp/x\u{2066}",
        "/tmp/x\u{200E}", "/tmp/x\u{200F}", "/tmp/x\u{061C}",
    ])
    func pathsWithControlOrBidiCharactersAreRefused(text: String) {
        #expect(classify(text) == .refuse)
        #expect(classify(text, .osc8) == .refuse)
    }

    @Test func zeroWidthJoinersAreAllowed() {
        #expect(classify("/tmp/\u{1F469}\u{200D}\u{1F4BB}") == .copyPath("/tmp/\u{1F469}\u{200D}\u{1F4BB}"))
    }

    @Test func emptyInvalidAndOverlongPathsAreRefused() {
        for text in ["", "file:", "file://", "file:///tmp/%FF", "hosts"] {
            #expect(classify(text) == .refuse, "\(text)")
        }
        let longest = "/" + String(repeating: "a", count: RemoteTabLink.maximumPathBytes - 1)
        #expect(classify(longest) == .copyPath(longest))
        #expect(classify(longest + "a") == .refuse)
        #expect(classify("file://" + longest + "a") == .refuse)
    }

    @Test(arguments: [TerminalOpenURLKind.text, .html])
    func filesGhosttyWritesAreNotServerPaths(kind: TerminalOpenURLKind) {
        #expect(classify("/tmp/screen.txt", kind) == .refuse)
        #expect(classify("file:///tmp/screen.txt", kind) == .refuse)
    }

    @Test(arguments: ["ssh://gordon/a", "batty://a/b", "javascript:alert(1)//a"])
    func otherSchemesAreRefused(text: String) {
        #expect(classify(text) == .refuse)
    }

    // MARK: Model

    @Test func fileLinkCopiesOpensNothingAndNamesTheServer() {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("file:///etc/hosts", kind: .unknown)
        #expect(record.copied == ["/etc/hosts"])
        #expect(model.notice == "Path on gordon copied")
        #expect(record.announced == ["Path on gordon copied"])
        #expect(opener.opened.isEmpty)
    }

    @Test func refusedLinkCopiesNothingAndShowsNoNotice() {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("file:///tmp/x%0Arm", kind: .unknown)
        #expect(record.copied.isEmpty)
        #expect(record.announced.isEmpty)
        #expect(model.notice == nil)
        #expect(opener.opened.isEmpty)
    }

    @Test(arguments: [TerminalOpenURLKind.unknown, .osc8])
    func webLinkThatDoesNotParseReachesNoOpener(kind: TerminalOpenURLKind) {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("http://[bad", kind: kind)
        #expect(opener.opened.isEmpty)
        #expect(record.copied.isEmpty)
        #expect(model.notice == nil)
    }

    @Test func webLinkOpensWithoutANotice() {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("https://example.com/a", kind: .unknown)
        #expect(opener.opened == [URL(string: "https://example.com/a")!])
        #expect(record.copied.isEmpty)
        #expect(model.notice == nil)
    }

    @Test func noticeHidesAfterFourSeconds() async {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("/etc/hosts", kind: .unknown)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(3)) == 0)
        #expect(model.notice != nil)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await model.noticeTask?.value
        #expect(model.notice == nil)
    }

    @Test func secondClickRestartsTheNotice() async {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.openLink("/etc/hosts", kind: .unknown)
        let first = model.noticeTask
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(3))
        model.openLink("/etc/passwd", kind: .unknown)
        await first?.value
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(3)) == 0)
        #expect(model.notice != nil)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await model.noticeTask?.value
        #expect(model.notice == nil)
        #expect(record.copied == ["/etc/hosts", "/etc/passwd"])
    }

    @Test(arguments: [RemoteConnectionState.live(.observer), .reconnecting(attempt: 1), .stopped(.released), .ended(exitCode: 0)])
    func copyWorksWhileObservingAndAfterTheTabEnds(connection: RemoteConnectionState) {
        defer { testDefaults.tearDown() }
        let model = makeModel()
        model.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: connection))
        #expect(model.connection == connection)
        model.openLink("/etc/hosts", kind: .unknown)
        #expect(record.copied == ["/etc/hosts"])
        #expect(model.notice == "Path on gordon copied")
    }

    // MARK: Wiring

    @Test(arguments: [TerminalOpenURLKind.unknown, .osc8])
    func remoteTabRoutesFileLinksToTheModel(kind: TerminalOpenURLKind) throws {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "gordon"),
                                 request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: clock)
        spec.linkOpener = opener
        let tab = TabRuntime(remote: spec)
        capture(try #require(tab.remote))
        let localOpener = FakeURLOpener()
        tab.terminalDelegate.urlOpener = localOpener

        tab.terminalDelegate.terminalDidRequestOpenURL("file:///etc/hosts", kind: kind)
        #expect(record.copied == ["/etc/hosts"])
        #expect(tab.remote?.notice == "Path on gordon copied")
        #expect(opener.opened.isEmpty)

        tab.terminalDelegate.terminalDidRequestOpenURL("https://example.com", kind: kind)
        #expect(opener.opened == [URL(string: "https://example.com")!])
        #expect(localOpener.opened.isEmpty)
    }

    @Test func localTabStillOpensFileLinks() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        tab.terminalDelegate.urlOpener = opener
        for text in ["file:///etc/hosts", "file://otherhost/etc/hosts", "/etc/hosts"] {
            tab.terminalDelegate.terminalDidRequestOpenURL(text, kind: .unknown)
        }
        #expect(opener.opened == [URL(string: "file:///etc/hosts")!, URL(string: "file://otherhost/etc/hosts")!])
    }
}
