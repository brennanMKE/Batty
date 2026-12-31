// RemoteTerminalLocatorTests.swift

@testable import BattyCLICore
import Darwin
import Testing

nonisolated struct RemoteTerminalLocatorTests {
    /// Processes 100, 101, … from the command up to its oldest parent.
    static func table(_ chain: [(name: String, device: String?)]) -> (pid_t) -> ProcessEntry? {
        { pid in
            let index = Int(pid) - 100
            guard chain.indices.contains(index) else { return nil }
            return ProcessEntry(parent: index + 1 < chain.count ? pid + 1 : 1, device: chain[index].device, name: chain[index].name)
        }
    }

    private func locate(_ chain: [(name: String, device: String?)]) -> RemoteTerminalLocator.Location {
        RemoteTerminalLocator.locate(from: 100, table: Self.table(chain))
    }

    @Test func findsTheAgentsTerminalWhenTheShellHasNone() {
        let location = locate([("batty", nil), ("zsh", nil), ("claude", "fake12"), ("zsh", "fake12"), ("belfry-host", nil)])
        #expect(location == .init(devicePath: "/dev/fake12", isInsideTmux: false, isInsideScreen: false))
    }

    @Test func usesDevTTYForItsOwnTerminal() {
        #expect(locate([("batty", "fake12"), ("zsh", "fake12"), ("belfry-host", nil)]).devicePath == "/dev/tty")
    }

    @Test func picksTheOutermostOfNestedTerminals() {
        #expect(locate([("batty", "fake30"), ("zsh", "fake30"), ("agent", "fake12"), ("belfry-host", nil)]).devicePath == "/dev/fake12")
    }

    @Test(arguments: ["belfry-host", "belfry-host-beta"])
    func stopsAtBelfryHost(program: String) {
        #expect(locate([("batty", nil), ("zsh", "fake12"), (program, "fake1"), ("zsh", "fake1")]).devicePath == "/dev/fake12")
    }

    @Test(arguments: ["belfry-host", "belfry-host-beta"], ["tmux", "screen"])
    func ignoresTmuxAndScreenAboveBelfry(program: String, multiplexer: String) {
        let location = locate([("batty", nil), ("zsh", "fake12"), (program, "fake1"), ("zsh", "fake1"), (multiplexer, nil)])
        #expect(location == .init(devicePath: "/dev/fake12", isInsideTmux: false, isInsideScreen: false))
    }

    @Test(arguments: ["belfry-host-x", "belfry"])
    func matchesBelfryNamesWhole(program: String) {
        #expect(locate([("batty", nil), ("zsh", "fake12"), (program, "fake1"), ("zsh", "fake1")]).devicePath == "/dev/fake1")
    }

    @Test func belfryNamesFitTheKernelsLimit() {
        #expect(RemoteTerminalLocator.belfryPrograms.allSatisfy { $0.utf8.count <= Int(MAXCOMLEN) })
    }

    @Test func findsNothingForADetachedProcess() {
        #expect(locate([("batty", nil), ("node", nil)]).devicePath == nil)
    }

    @Test(arguments: [("tmux", true, false), ("screen", false, true), ("SCREEN", false, true), ("screen-5.0.1", false, true), ("screenshot", false, false)])
    func reportsTmuxAndScreen(name: String, tmux: Bool, screen: Bool) {
        let location = locate([("batty", nil), ("zsh", "fake12"), (name, nil)])
        #expect(location == .init(devicePath: "/dev/fake12", isInsideTmux: tmux, isInsideScreen: screen))
    }

    @Test func endsOnACycleOrAMissingParent() {
        var reads = 0
        let cycle = RemoteTerminalLocator.locate(from: 100) { pid in
            reads += 1
            return ProcessEntry(parent: pid == 100 ? 101 : 100, device: nil, name: "zsh")
        }
        #expect(cycle.devicePath == nil)
        #expect(reads == RemoteTerminalLocator.maxSteps)
        #expect(RemoteTerminalLocator.locate(from: 100) { _ in nil }.devicePath == nil)
    }

    /// Reads one process only; nothing here opens or writes a terminal.
    @Test func liveReaderReadsThisProcess() throws {
        let entry = try #require(LiveProcessTable.entry(pid: getpid()))
        #expect(entry.parent == getppid())
        #expect(!entry.name.isEmpty)
    }
}
