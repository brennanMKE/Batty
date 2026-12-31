// TabRuntimeHostBackendTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import Foundation
import BattyXPCCore
import GhosttyTerminal
import Testing

@MainActor
struct TabRuntimeHostBackendTests {
    private let testDefaults = TestDefaults()

    /// The default factory under `swift test`: the fail-closed bundle check
    /// keeps every Tab on `.exec`, so tests never reach the real BattyHost.
    @Test func gateOffKeepsExecBackend() {
        let tab = TabRuntime()
        #expect(tab.hostBridge == nil)
        guard case .exec = tab.terminal.configuration.backend else {
            Issue.record("expected the exec backend")
            return
        }
    }

    @Test func disabledFactoryKeepsExecBackend() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        #expect(tab.hostBridge == nil)
    }

    @Test func gateOnUsesInMemoryBackend() {
        let transport = FakeTransport()
        let factory = HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport)
        }
        let tab = TabRuntime(workingDirectory: "/tmp", command: "htop", hostBridgeFactory: factory)
        let bridge = tab.hostBridge
        #expect(bridge != nil)
        guard case .inMemory = tab.terminal.configuration.backend else {
            Issue.record("expected the in-memory backend")
            return
        }
        let paneID = UUID()
        let sessionID = UUID()
        tab.attachContext(paneID: paneID, sessionID: sessionID)
        bridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        guard case .start(let id, let spec)? = transport.calls.first else {
            Issue.record("expected a start")
            return
        }
        #expect(id == tab.id)
        #expect(spec.env["BATTY_TAB_ID"] == tab.id.uuidString)
        #expect(spec.env["BATTY_PANE_ID"] == paneID.uuidString)
        #expect(spec.env["BATTY_SESSION_ID"] == sessionID.uuidString)
        #expect(spec.cwd == "/tmp")
        #expect(spec.argv.last == "exec -l " + CommandPaneLaunch.commandLine(for: "htop", shell: SettingsPreference.resolvedShell(), exitReport: tab.commandExitReport))
    }

    @Test func commandTabPassesTheWrappedExitReportingCommandLine() throws {
        var captured: HostSpawnInputs?
        let factory = HostBridgeFactory { _, inputs in
            captured = inputs
            return nil
        }
        let tab = TabRuntime(command: "make test", hostBridgeFactory: factory)
        let inputs = try #require(captured)
        let expected = CommandPaneLaunch.commandLine(for: "make test", shell: SettingsPreference.resolvedShell(), exitReport: tab.commandExitReport)
        #expect(inputs.commandOverride == expected)
        #expect(expected.contains("]2;batty-exit-"))
    }

    /// Closing a Tab ends its Terminal Session (#0696 rule 2); the single
    /// choke point is `releaseTerminalView`.
    @Test func releasingTheTerminalViewClosesTheHostSession() throws {
        let transport = FakeTransport()
        let factory = HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport)
        }
        let tab = TabRuntime(hostBridgeFactory: factory)
        let store = TerminalHostStore()
        _ = try #require(store.terminalView(for: tab, windowID: WindowID()))
        tab.hostBridge?.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
        store.releaseTerminalView(forTabID: tab.id)
        #expect(transport.calls.last == .close)
    }

    private func gatedFactory(bundleIdentifier: String? = ServiceNames.Variant.beta.appBundleIdentifier, optIn: Bool) -> HostBridgeFactory {
        let defaults = testDefaults.defaults
        defaults.set(optIn, forKey: SettingsPreference.keepTerminalsRunningKey)
        let client = HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard)
        return .gated(bundleIdentifier: { bundleIdentifier }, defaults: defaults, client: { client })
    }

    /// Keep terminals running turned off, in an app bundle.
    @Test func settingOffKeepsExecBackend() {
        let tab = TabRuntime(hostBridgeFactory: gatedFactory(optIn: false))
        #expect(tab.hostBridge == nil)
        guard case .exec = tab.terminal.configuration.backend else {
            Issue.record("expected the exec backend")
            return
        }
    }

    @Test func unknownBundleKeepsExecBackend() {
        let tab = TabRuntime(hostBridgeFactory: gatedFactory(bundleIdentifier: "com.example.other", optIn: true))
        #expect(tab.hostBridge == nil)
    }

    /// The control for the two above: the setting on in an app bundle does
    /// give the Tab a host bridge.
    @Test func settingOnInAnAppBundleUsesTheHelper() {
        let tab = TabRuntime(hostBridgeFactory: gatedFactory(optIn: true))
        #expect(tab.hostBridge != nil)
        guard case .inMemory = tab.terminal.configuration.backend else {
            Issue.record("expected the in-memory backend")
            return
        }
    }

    @Test func execTabDoesNotKeepRunningAfterQuit() {
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        #expect(!tab.keepsRunningAfterQuit)
    }

    @Test func helperTabKeepsRunningAfterQuit() {
        let tab = TabRuntime(hostBridgeFactory: gatedFactory(optIn: true))
        #expect(tab.keepsRunningAfterQuit)
    }

    /// The in-process debug transport is never on fallback, yet its PTY
    /// still dies with Batty.
    @Test func inProcessDebugTabDoesNotKeepRunningAfterQuit() throws {
        let factory = gatedFactory(optIn: true)
        testDefaults.defaults.set(true, forKey: HostBridgeFactory.inProcessDebugKey)
        let tab = TabRuntime(hostBridgeFactory: factory)
        let bridge = try #require(tab.hostBridge)
        #expect(!bridge.isOnFallback)
        #expect(!tab.keepsRunningAfterQuit)
    }

    /// Decision 2 for a Tab restored at launch that was never shown: it has
    /// no terminal view, and closing it must still end its Terminal Session.
    @Test func closingARestoredTabThatWasNeverShownClosesItsHostSession() throws {
        let transport = FakeTransport()
        let factory = HostBridgeFactory { tabID, inputs in
            HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport, mode: .restore)
        }
        let shown = TabRuntime(hostBridgeFactory: .disabled)
        let restored = TabRuntime(hostBridgeFactory: factory)
        restored.hostBridge?.resolveRestore(.attach)
        let pane = PaneRuntime(tabs: [shown, restored])
        #expect(!TerminalHostStore.shared.hasTerminalView(forTabID: restored.id))
        pane.removeTab(id: restored.id)
        #expect(transport.calls == [.close])
    }
}
