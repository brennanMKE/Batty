// TabTitleFormatterTests.swift

import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit

struct TabTitleFormatterTests {

    // MARK: stripShellPromptPrefix

    @Test func stripsTypicalUserHostHomePrefix() {
        let result = TabTitleFormatter.stripShellPromptPrefix("brennan@macbook-air-m4-brennan-2:~")
        #expect(result == "~")
    }

    @Test func stripsUserHostPathPrefix() {
        let result = TabTitleFormatter.stripShellPromptPrefix("brennan@host:~/Developer/Batty")
        #expect(result == "~/Developer/Batty")
    }

    @Test func stripsUserHostAbsolutePathPrefix() {
        let result = TabTitleFormatter.stripShellPromptPrefix("brennan@host:/var/log")
        #expect(result == "/var/log")
    }

    @Test func preservesTitlesWithoutUserHostPrefix() {
        let result = TabTitleFormatter.stripShellPromptPrefix("vim - file.txt")
        #expect(result == "vim - file.txt")
    }

    @Test func preservesColonTitlesThatLackAt() {
        // "X: Y" looks superficially like a prefix but has no @ — leave it.
        let result = TabTitleFormatter.stripShellPromptPrefix("MyTUI: status")
        #expect(result == "MyTUI: status")
    }

    @Test func returnsNilForEmptyOrWhitespace() {
        #expect(TabTitleFormatter.stripShellPromptPrefix("") == nil)
        #expect(TabTitleFormatter.stripShellPromptPrefix("   ") == nil)
    }

    @Test func returnsNilWhenStrippedRemainderIsEmpty() {
        // "brennan@host:" with nothing after the colon — no useful content.
        #expect(TabTitleFormatter.stripShellPromptPrefix("brennan@host:") == nil)
    }

    // MARK: prettifyPath

    @Test func prettifyCollapsesLiteralHome() {
        #expect(TabTitleFormatter.prettifyPath("~") == "~")
    }

    @Test func prettifyCollapsesHomeAbsolute() {
        #expect(TabTitleFormatter.prettifyPath(NSHomeDirectory()) == "~")
    }

    @Test func prettifyPreservesRoot() {
        #expect(TabTitleFormatter.prettifyPath("/") == "/")
    }

    @Test func prettifyShowsBasenameForHomeRelative() {
        #expect(TabTitleFormatter.prettifyPath("~/Developer/Batty") == "Batty")
    }

    @Test func prettifyShowsBasenameForAbsoluteUnderHome() {
        let path = NSHomeDirectory() + "/Developer/Batty"
        #expect(TabTitleFormatter.prettifyPath(path) == "Batty")
    }

    @Test func prettifyShowsBasenameForAbsolutePath() {
        #expect(TabTitleFormatter.prettifyPath("/var/log") == "log")
    }

    @Test func prettifyPassesPlainStringsThrough() {
        // No directory separators — return as-is.
        #expect(TabTitleFormatter.prettifyPath("plainword") == "plainword")
    }

    // MARK: chipTitle integration

    @Test func chipPrefersUserOverride() {
        let tab = TabRuntime(titleOverride: "Frontend")
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Frontend")
    }

    @Test func chipFallsBackToFallbackWhenNoSignals() {
        let tab = TabRuntime()
        // Without titleOverride, without a live title, without a cwd, the
        // result is the supplied fallback.
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Tab")
        #expect(TabTitleFormatter.chipTitle(for: tab, fallback: "Tab 7") == "Tab 7")
    }

    @Test func chipUsesRunningCommandWhenSet() {
        let tab = TabRuntime()
        tab.runningCommandDisplayName = "Claude Code"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Claude Code")
    }

    @Test func chipRunningCommandBeatsFallback() {
        // With no titleOverride, no OSC title, no cwd, the fallback would be
        // returned — runningCommandDisplayName preempts the fallback.
        let tab = TabRuntime()
        tab.runningCommandDisplayName = "Aider"
        #expect(TabTitleFormatter.chipTitle(for: tab, fallback: "Tab 3") == "Aider")
    }

    @Test func chipOverrideBeatsRunningCommand() {
        let tab = TabRuntime(titleOverride: "Frontend")
        tab.runningCommandDisplayName = "Claude Code"
        // User-set Rename wins absolutely, even when a TUI is running.
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Frontend")
    }

    @Test func chipIgnoresEmptyRunningCommand() {
        let tab = TabRuntime()
        tab.runningCommandDisplayName = ""
        // Empty string is treated as "not set" — fall through to fallback.
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Tab")
    }

    @Test func chipClearingRunningCommandRevertsToPriorChain() {
        let tab = TabRuntime()
        tab.runningCommandDisplayName = "Claude Code"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Claude Code")
        tab.runningCommandDisplayName = nil
        // With no other signals, falls back to the supplied fallback.
        #expect(TabTitleFormatter.chipTitle(for: tab) == "Tab")
    }
}

/// A remote Tab names itself after the folder its server reports (#0941).
@MainActor
struct RemoteTabTitleFolderTests {
    private func remoteTab(folder: String?, title: String? = nil, home: String? = nil) -> TabRuntime {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "yoyo"), request: .attach(terminalID: "t1", role: .controller))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller),
            metadata: TerminalMetadata(title: title, workingDirectory: folder), home: home))
        return tab
    }

    @Test func remoteTabWithMetadataFolderShowsBasename() {
        #expect(TabTitleFormatter.chipTitle(for: remoteTab(folder: "/home/pi/src/belfry")) == "belfry")
    }

    @Test func remoteHomeShowsTilde() {
        #expect(TabTitleFormatter.chipTitle(for: remoteTab(folder: "/home/pi", home: "/home/pi")) == "~")
    }

    @Test func remoteHomeWithoutKnownHomeShowsBasename() {
        #expect(TabTitleFormatter.chipTitle(for: remoteTab(folder: "/home/pi")) == "pi")
        let macHome = NSHomeDirectory()
        #expect(TabTitleFormatter.chipTitle(for: remoteTab(folder: macHome)) == (macHome as NSString).lastPathComponent)
    }

    @Test func remoteFolderUnderLocalTitleAndOverride() {
        let titled = remoteTab(folder: "/home/pi/src/belfry")
        titled.terminalDelegate.terminalDidChangeTitle("vim notes")
        #expect(TabTitleFormatter.chipTitle(for: titled) == "vim notes")

        let renamed = remoteTab(folder: "/home/pi/src/belfry")
        renamed.titleOverride = "mine"
        #expect(TabTitleFormatter.chipTitle(for: renamed) == "mine")

        let running = remoteTab(folder: "/home/pi/src/belfry")
        running.runningCommandDisplayName = "Claude Code"
        #expect(TabTitleFormatter.chipTitle(for: running) == "Claude Code")
    }

    @Test func remoteMetadataTitleBeatsFolder() {
        #expect(TabTitleFormatter.chipTitle(for: remoteTab(folder: "/home/pi/src/belfry", title: "pi@yoyo: ~/src")) == "src")
    }

    @Test func remoteOSCWorkingDirectoryWinsOverMetadata() {
        let tab = remoteTab(folder: "/home/pi/b")
        tab.workingDirectory = "/home/pi/a"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "a")
    }

    private func describedTab(_ description: String?, control: RemoteControlInfo? = nil) -> TabRuntime {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "yoyo"), request: .attach(terminalID: "t1", role: .controller))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller),
            metadata: TerminalMetadata(title: "pi@yoyo: ~/src", workingDirectory: "/home/pi/src", description: description), control: control))
        return tab
    }

    @Test func remoteDescriptionTitlesTheTab() {
        #expect(TabTitleFormatter.chipTitle(for: describedTab("deploy")) == "deploy")
        #expect(TabTitleFormatter.chipTitle(for: describedTab("  ")) == "src")
        #expect(TabTitleFormatter.chipTitle(for: describedTab(nil)) == "src")
    }

    @Test func renameBeatsRemoteDescription() {
        let tab = describedTab("deploy")
        tab.titleOverride = "mine"
        #expect(TabTitleFormatter.chipTitle(for: tab) == "mine")
    }

    @Test func agentNameBeatsRemoteDescription() {
        #expect(TabTitleFormatter.chipTitle(for: describedTab("Run the iOS build", control: AgentTerminalFixture.control())) == "ios-build")
    }

    @Test func knownDescriptionTitlesAReconnectTabAtOnce() {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "yoyo"), request: .attach(terminalID: "t1", role: .controller))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        spec.knownDescription = "deploy"
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "deploy")
    }

    @Test func localTabIgnoresRemoteRules() {
        let nested = TabRuntime(hostBridgeFactory: .disabled)
        nested.workingDirectory = NSHomeDirectory() + "/zz-0941-nonproject"
        #expect(TabTitleFormatter.chipTitle(for: nested) == "zz-0941-nonproject")
        let home = TabRuntime(hostBridgeFactory: .disabled)
        home.workingDirectory = NSHomeDirectory()
        #expect(TabTitleFormatter.chipTitle(for: home) == "~")
    }
}
