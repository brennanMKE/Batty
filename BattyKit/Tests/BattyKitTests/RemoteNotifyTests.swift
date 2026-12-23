// RemoteNotifyTests.swift

@testable import batty
import BattyCLICore
import BattyXPCCore
import Darwin
import Foundation
import PTYShim
import Testing

/// A `RemoteNotify` whose process table, tmux and writer are all invented.
nonisolated final class RemoteNotifyFixture {
    typealias Chain = [(name: String, device: String?)]
    static let agent: Chain = [("batty", nil), ("zsh", nil), ("claude", "fake12"), ("belfry-host", nil)]
    static let tmux: Chain = [("batty", "fake12"), ("zsh", "fake12"), ("tmux", nil)]
    static let screen: Chain = [("batty", "fake12"), ("zsh", "fake12"), ("SCREEN", nil)]
    static let detached: Chain = [("batty", nil), ("node", nil)]

    var chain: Chain = agent
    var environment = AgentContextNoteRemoteRefusalTests.belfry
    var context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
    var tmuxAnswer: String?
    var writeError: String?
    private(set) var writes: [(data: Data, path: String)] = []
    private(set) var tmuxQueries: [[String]] = []
    private(set) var reads = 0

    func make() -> RemoteNotify {
        let table = RemoteTerminalLocatorTests.table(chain)
        return RemoteNotify(
            context: context, environment: environment, own: .prod, processID: 100,
            processTable: { pid in
                self.reads += 1
                return table(pid)
            },
            tmux: { arguments in
                self.tmuxQueries.append(arguments)
                return self.tmuxAnswer
            },
            write: { data, path throws(TerminalDeviceWriter.WriteError) in
                if let reason = self.writeError { throw TerminalDeviceWriter.WriteError(reason: reason) }
                self.writes.append((data, path))
            })
    }

    func failure(title: String = "Done", tab: String? = nil) -> String? {
        do throws(RemoteNotify.Failure) {
            _ = try make().send(title: title, body: nil, tab: tab)
            return nil
        } catch {
            return error.message
        }
    }
}

nonisolated struct RemoteNotifyTests {
    private static let unused = "Batty on cameron was not used."

    @Test func writesOneSequenceAndReportsTheRoute() throws {
        let fixture = RemoteNotifyFixture()
        let reply = try fixture.make().send(title: "Tests passed", body: "12 of 12", tab: nil)
        #expect(fixture.writes.map(\.data) == [Data("\u{1B}]777;notify;Tests passed;12 of 12\u{07}".utf8)])
        #expect(fixture.writes.map(\.path) == ["/dev/fake12"])
        #expect(fixture.tmuxQueries.isEmpty)
        #expect(reply == RemoteNotify.Reply(result: "sent", route: "terminal", host: "cameron", terminalID: "t-0996abcd", truncated: false))
    }

    @Test func jsonNamesRouteHostAndTruncation() throws {
        let fixture = RemoteNotifyFixture()
        let reply = try fixture.make().send(title: String(repeating: "a", count: 64), body: nil, tab: nil)
        let object = try #require(JSONSerialization.jsonObject(with: Data(RemoteNotify.jsonText(reply).utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["result", "route", "host", "terminalID", "truncated"])
        #expect(object["route"] as? String == "terminal")
        #expect(object["result"] as? String == "sent")
        #expect(object["truncated"] as? Bool == true)
        fixture.context.host = nil
        let unnamed = try RemoteNotify.jsonText(fixture.make().send(title: "t", body: nil, tab: nil))
        #expect(!unnamed.contains("\"host\""))
    }

    @Test func plainReplySaysSentNotShown() throws {
        let fixture = RemoteNotifyFixture()
        #expect(RemoteNotify.plainText(try fixture.make().send(title: "t", body: nil, tab: nil)) == "batty: sent from cameron to the Mac showing this terminal")
        fixture.context.host = nil
        #expect(RemoteNotify.plainText(try fixture.make().send(title: "t", body: nil, tab: nil)) == "batty: sent to the Mac showing this terminal")
    }

    @Test func noTerminalFailsWithoutWriting() {
        let fixture = RemoteNotifyFixture()
        fixture.chain = RemoteNotifyFixture.detached
        #expect(fixture.failure() == "batty: notify: can't find this terminal: neither this command nor its parent processes have one (a background or detached process?). \(Self.unused)")
        #expect(fixture.writes.isEmpty)
    }

    @Test func openOrWriteErrorFails() {
        let fixture = RemoteNotifyFixture()
        fixture.writeError = "Permission denied"
        #expect(fixture.failure() == "batty: notify: can't write to this terminal (/dev/fake12: Permission denied). \(Self.unused)")
    }

    @Test func tabIsRefusedBeforeLocating() {
        let fixture = RemoteNotifyFixture()
        #expect(fixture.failure(tab: UUID().uuidString) == "batty: notify: --tab isn't available in a remote terminal; the notification goes to the Tab showing this terminal. \(Self.unused)")
        #expect(fixture.reads == 0)
        #expect(fixture.writes.isEmpty)
    }

    @Test func titleOfOnlyControlsFailsAsAnEmptyOne() {
        let fixture = RemoteNotifyFixture()
        #expect(fixture.failure(title: "\u{1B}\n") == "batty: --title must not be empty")
        #expect(fixture.reads == 0)
    }

    @Test func tmuxOffFailsAndNamesTheSetting() {
        let fixture = RemoteNotifyFixture()
        fixture.chain = RemoteNotifyFixture.tmux
        fixture.tmuxAnswer = "off\n"
        #expect(fixture.failure() == "batty: notify: tmux drops notifications unless passthrough is on; run \"tmux set -g allow-passthrough all\" and try again. \(Self.unused)")
        #expect(fixture.writes.isEmpty)
        #expect(fixture.tmuxQueries == [["show-options", "-Apv", "allow-passthrough"]])
    }

    @Test(arguments: ["on\n", "all\n", "", nil])
    func tmuxOnAllOrUnknownSendsWrapped(answer: String?) throws {
        let fixture = RemoteNotifyFixture()
        fixture.chain = RemoteNotifyFixture.tmux
        fixture.environment["TMUX_PANE"] = "%3"
        fixture.tmuxAnswer = answer
        _ = try fixture.make().send(title: "t", body: "b", tab: nil)
        #expect(fixture.writes.map(\.data) == [Data("\u{1B}Ptmux;\u{1B}\u{1B}]777;notify;t;b\u{07}\u{1B}\\".utf8)])
        #expect(fixture.writes.map(\.path) == ["/dev/tty"])
        #expect(fixture.tmuxQueries == [["show-options", "-Apv", "-t", "%3", "allow-passthrough"]])
    }

    @Test func screenFails() {
        let fixture = RemoteNotifyFixture()
        fixture.chain = RemoteNotifyFixture.screen
        #expect(fixture.failure() == "batty: notify: GNU screen doesn't pass notifications on. \(Self.unused)")
        #expect(fixture.writes.isEmpty)
    }

    @Test func noFailureTextOmitsThatTheHostWasNotUsed() throws {
        var messages: [String?] = []
        for (chain, answer, error, tab) in [
            (RemoteNotifyFixture.detached, nil, nil, nil), (RemoteNotifyFixture.screen, nil, nil, nil),
            (RemoteNotifyFixture.tmux, "off", nil, nil), (RemoteNotifyFixture.agent, nil, "x", nil),
            (RemoteNotifyFixture.agent, nil, nil, "tab"),
        ] as [(RemoteNotifyFixture.Chain, String?, String?, String?)] {
            let fixture = RemoteNotifyFixture()
            fixture.context.host = nil
            fixture.chain = chain
            fixture.tmuxAnswer = answer
            fixture.writeError = error
            messages.append(fixture.failure(tab: tab))
        }
        for message in messages {
            let message = try #require(message)
            #expect(message.hasPrefix("batty: notify: "))
            #expect(message.hasSuffix(" Batty on this server was not used."))
        }
    }

    @Test func boundedCommandReturnsOutputOnlyOnSuccess() {
        #expect(BoundedCommand.output(executable: "/bin/echo", arguments: ["off"], timeout: 60) == "off\n")
        #expect(BoundedCommand.output(executable: "/usr/bin/false", arguments: [], timeout: 60) == nil)
        #expect(BoundedCommand.output(executable: "/nonexistent/tmux", arguments: [], timeout: 60) == nil)
    }
}

/// Every device here is a pseudo-terminal the test opened itself.
nonisolated struct RemoteNotifyWriterTests {
    private struct PrivateTerminal {
        var master: Int32 = -1
        var slave: Int32 = -1
        let path: String

        init() throws {
            var name = [CChar](repeating: 0, count: 128)
            try #require(openpty(&master, &slave, &name, nil, nil) == 0)
            path = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }

        func close() {
            Darwin.close(master)
            Darwin.close(slave)
        }
    }

    @Test func bytesReachTheOtherSide() throws {
        OpenFileCensus.note("bytesReachTheOtherSide")
        let terminal = try PrivateTerminal()
        defer { terminal.close() }
        let sent = try #require(TerminalNotification(title: "Tests passed", body: "12 of 12 👍")).sequence
        guard Self.writes(sent, to: terminal.path) else { return }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = read(terminal.master, &buffer, buffer.count)
        #expect(Data(buffer.prefix(max(0, count))) == sent)
    }

    @Test func aFullTerminalFailsAtTheDeadline() throws {
        OpenFileCensus.note("aFullTerminalFailsAtTheDeadline")
        let terminal = try PrivateTerminal()
        defer { terminal.close() }
        #expect(fcntl(terminal.slave, F_SETFL, O_NONBLOCK) == 0)
        let filler = [UInt8](repeating: 0x78, count: 256)
        while Darwin.write(terminal.slave, filler, filler.count) > 0 {}
        #expect(errno == EAGAIN)
        Self.expectFullAtTheDeadline(terminal.path)
    }

    @Test func aRegularFileIsRefused() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteNotifyWriterTests-\(UUID().uuidString)")
        try Data("kept".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        for path in [url.path, "/dev/null"] {
            #expect(throws: TerminalDeviceWriter.WriteError(reason: "not a terminal")) {
                try TerminalDeviceWriter.write(Data("x".utf8), to: path, deadline: .now + .seconds(60))
            }
        }
        #expect(try Data(contentsOf: url) == Data("kept".utf8))
        #expect(throws: TerminalDeviceWriter.WriteError(reason: "No such file or directory")) {
            try TerminalDeviceWriter.write(Data("x".utf8), to: url.path + "-missing", deadline: .now + .seconds(60))
        }
    }

    // MARK: - File numbers of FD_SETSIZE and higher, each in a child process of its own

    /// Takes every low file number of this process, so only for a child process.
    private static func takeLowFileNumbers() throws {
        var limit = rlimit()
        try #require(getrlimit(RLIMIT_NOFILE, &limit) == 0)
        limit.rlim_cur = max(limit.rlim_cur, min(4096, limit.rlim_max))
        try #require(setrlimit(RLIMIT_NOFILE, &limit) == 0)
        let null = open("/dev/null", O_RDONLY)
        try #require(null >= 0)
        var last = null
        while last >= 0, last < FD_SETSIZE { last = dup(null) }
        try #require(last >= FD_SETSIZE)
    }

    /// So that a test can't pass without testing a high number.
    private static func requireHighFileNumber(_ path: String) throws {
        let fd = open(path, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        try #require(fd >= FD_SETSIZE)
        close(fd)
    }

    private static func fill(_ terminal: PrivateTerminal) throws {
        try #require(fcntl(terminal.slave, F_SETFL, O_NONBLOCK) == 0)
        let filler = [UInt8](repeating: 0x78, count: 256)
        while Darwin.write(terminal.slave, filler, filler.count) > 0 {}
        try #require(errno == EAGAIN)
    }

    /// Reports an error itself: one thrown by a child process ends it without a reason.
    private static func writes(_ data: Data, to path: String) -> Bool {
        do {
            try TerminalDeviceWriter.write(data, to: path, deadline: .now + .seconds(60))
            return true
        } catch {
            Issue.record("the write failed: \(error.reason); \(OpenFileCensus.summary())")
            return false
        }
    }

    private static func expectWritten(to path: String, readFrom master: Int32) {
        let sent = Data("sent".utf8)
        guard writes(sent, to: path) else { return }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(master, &buffer, buffer.count)
        #expect(Data(buffer.prefix(max(0, count))) == sent)
    }

    private static func expectWrittenWhileReading(_ terminal: PrivateTerminal) {
        let master = terminal.master
        let arrived = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = read(master, &buffer, buffer.count)
                guard count > 0 else { return }
                if buffer.prefix(count).contains(UInt8(ascii: "!")) {
                    arrived.signal()
                    return
                }
            }
        }
        guard writes(Data("sent!".utf8), to: terminal.path) else { return }
        #expect(arrived.wait(timeout: .now() + 60) == .success)
    }

    private static func expectFullAtTheDeadline(_ path: String) {
        #expect(throws: TerminalDeviceWriter.WriteError(reason: "it is full or paused"), "\(OpenFileCensus.summary())") {
            try TerminalDeviceWriter.write(Data("x".utf8), to: path, deadline: .now - .seconds(1))
        }
    }

    @Test func aHighFileNumberIsWritten() async {
        await #expect(processExitsWith: .success) {
            let terminal = try PrivateTerminal()
            try Self.takeLowFileNumbers()
            try Self.requireHighFileNumber(terminal.path)
            Self.expectWritten(to: terminal.path, readFrom: terminal.master)
        }
    }

    @Test func aHighFileNumberFailsAtTheDeadlineWhenTheTerminalIsFull() async {
        await #expect(processExitsWith: .success) {
            let terminal = try PrivateTerminal()
            try Self.fill(terminal)
            try Self.takeLowFileNumbers()
            try Self.requireHighFileNumber(terminal.path)
            Self.expectFullAtTheDeadline(terminal.path)
        }
    }

    /// Passes whether or not the writer is already waiting when the reading starts.
    @Test func aHighFileNumberIsWrittenOnceThereIsRoom() async {
        await #expect(processExitsWith: .success) {
            let terminal = try PrivateTerminal()
            try Self.fill(terminal)
            try Self.takeLowFileNumbers()
            try Self.requireHighFileNumber(terminal.path)
            Self.expectWrittenWhileReading(terminal)
        }
    }

    /// `/dev/tty` is the usual path, and the one `poll` can't wait for. The
    /// other side stays open: closing it would send the child SIGHUP.
    @Test func theControllingTerminalWorksWithAHighFileNumber() async {
        await #expect(processExitsWith: .success) {
            try #require(setsid() > 0, "errno \(errno)")
            let terminal = try PrivateTerminal()
            let setControllingTerminal: UInt = 0x2000_7461 // TIOCSCTTY, which Swift doesn't import
            try #require(ioctl(terminal.slave, setControllingTerminal, 0) == 0)
            try Self.takeLowFileNumbers()
            try Self.requireHighFileNumber("/dev/tty")
            Self.expectWritten(to: "/dev/tty", readFrom: terminal.master)
            try Self.fill(terminal)
            Self.expectFullAtTheDeadline("/dev/tty")
        }
    }

    /// In a child process, or another test could be given the closed number.
    @Test func waitWritableReportsABadFile() async {
        await #expect(processExitsWith: .success) {
            var timeout = timeval()
            #expect(batty_wait_writable(-1, &timeout) == -1)
            #expect(errno == EBADF)
            let closed = open("/dev/null", O_WRONLY)
            try #require(closed >= 0)
            close(closed)
            #expect(batty_wait_writable(closed, &timeout) == -1)
            #expect(errno == EBADF)
        }
    }
}
