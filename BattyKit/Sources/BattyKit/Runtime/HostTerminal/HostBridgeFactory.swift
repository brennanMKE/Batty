// HostBridgeFactory.swift

import AppKit
import BattyXPCCore
import Foundation
import GhosttyKit
import GhosttyTerminal

/// Decides, per Tab, whether it runs on a PTY Batty owns (#0696) or on
/// libghostty's own exec backend.
public struct HostBridgeFactory {
    let make: (_ tabID: UUID, _ inputs: HostSpawnInputs) -> (HostTerminalBridge, InMemoryTerminalSession)?

    /// The `.exec` backend for every Tab.
    public static let disabled = HostBridgeFactory { _, _ in nil }

    /// BattyHost when
    /// ``SettingsPreference/hostTerminalsEnabled(defaults:bundleIdentifier:)``
    /// says so; `.exec` otherwise, and also while the helper is unreachable
    /// or from another protocol version.
    public static let live = gated(bundleIdentifier: { Bundle.main.bundleIdentifier }, defaults: .standard, client: { .shared })

    static func gated(bundleIdentifier: @escaping () -> String?, defaults: UserDefaults, client: @escaping () -> HostClient) -> HostBridgeFactory {
        HostBridgeFactory { tabID, inputs in
            guard SettingsPreference.hostTerminalsEnabled(defaults: defaults, bundleIdentifier: bundleIdentifier()) else { return nil }
            if defaults.bool(forKey: inProcessDebugKey) {
                return HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: InProcessPTYTransport())
            }
            return helper(client()).make(tabID, inputs)
        }
    }

    /// Debug A/B for latency (Q5): the Phase 0 in-process PTY instead of the
    /// helper. Set by hand with `defaults write`.
    static let inProcessDebugKey = "co.sstools.Batty.hostInProcessPTY"

    /// Tabs on `client`, unless it can't be used: then `.exec`, and one
    /// reconnect attempt for the next Tab.
    static func helper(_ client: HostClient) -> HostBridgeFactory {
        HostBridgeFactory { tabID, inputs in
            let status = client.currentStatus
            switch status {
            case .disabled:
                client.start()
            case .connecting, .connected:
                break
            case .unavailable:
                client.start()
                return nil
            case .versionMismatch:
                return nil
            }
            let made = HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: HostSocketTransport(client: client), fallback: inProcessFallback)
            showWaiting(made.0, whenDelayed: client)
            return made
        }
    }

    /// Tabs rebuilt from the layout snapshot at launch: each waits for the
    /// restore pass to say whether to attach, show an exit, or start fresh.
    static func restoring(_ client: HostClient) -> HostBridgeFactory {
        HostBridgeFactory { tabID, inputs in
            let made = HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: HostSocketTransport(client: client, restoredSessionID: tabID), mode: .restore, fallback: inProcessFallback)
            showWaiting(made.0, whenDelayed: client)
            return made
        }
    }

    /// Not through the transport: a restored Tab isn't bound to one until the
    /// restore pass has an answer.
    private static func showWaiting(_ bridge: HostTerminalBridge, whenDelayed client: HostClient) {
        client.whenDelayed(bridge.tabID) { [weak bridge] in bridge?.showWaiting() }
    }

    /// If the helper can't be reached before a Tab's shell runs, the Tab gets
    /// a PTY in this process instead of an error. Its surface is already
    /// `.inMemory`, so libghostty's exec backend can't take over.
    static let inProcessFallback: @Sendable () -> any TerminalTransport = { InProcessPTYTransport() }
}

extension HostSpawnInputs {
    /// What libghostty's exec backend would see for this Tab right now.
    static func live(tabID: UUID, paneID: UUID?, sessionID: UUID?, commandOverride: String?, workingDirectory: String?) -> HostSpawnInputs {
        HostSpawnInputs(
            tabID: tabID,
            paneID: paneID,
            sessionID: sessionID,
            commandOverride: commandOverride,
            shell: SettingsPreference.resolvedShell(),
            workingDirectory: workingDirectory,
            baseEnvironment: ProcessInfo.processInfo.environment,
            resourcesDirectory: GhosttyRuntimeResources.directoryURL?.path,
            homeDirectory: NSHomeDirectory(),
            bundlePath: Bundle.main.bundlePath,
            cursorBlink: TerminalAppearance.resolved(defaults: .standard).blink,
            termProgramVersion: ghosttyVersion,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
    }

    private static let ghosttyVersion: String = {
        let info = ghostty_info()
        let maybeVersion: UnsafePointer<CChar>? = info.version
        guard let version = maybeVersion else { return "" }
        let bytes = UnsafeRawBufferPointer(start: version, count: Int(info.version_len))
        return String(decoding: bytes, as: UTF8.self)
    }()
}
