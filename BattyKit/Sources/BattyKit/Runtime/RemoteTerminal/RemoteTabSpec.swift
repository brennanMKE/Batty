// RemoteTabSpec.swift

import AppKit
import BelfryProtocol
import Foundation
import HostProtocol

/// What a remote Tab is built from. `channel`, `clock` and `network` are seams for
/// tests; `controls` is the app's registry of live remote Tabs.
public struct RemoteTabSpec {
    public var server: RemoteServerRef
    public var request: RemoteTerminalRequest
    var channel: any RemoteGatewayChannel = GatewayClient.shared
    var clock: any SchedulingClock = SystemClock()
    var controls: RemoteControlRegistry? = nil
    /// Reconnects the Tab when the network changes; nil in tests that don't
    /// script the network.
    var network: RemoteNetworkCoordinator?
    /// The description the Remote Terminals list knows for an attach or
    /// restore, so the Tab is titled before any frame arrives.
    var knownDescription: String? = nil
    /// The folder on the server that the list knows for a running Project's
    /// terminal, or the one it was started in. Without it the folder isn't
    /// known until the Tab connects.
    var knownFolder: String? = nil
    /// The modes a restored Tab's terminal had when Batty last saw it.
    var savedModes: SavedTerminalModes? = nil
    /// Every alert up to this output offset was reported before the relaunch.
    var alertsReportedTo: UInt64? = nil
    /// This Tab may show and control the terminal that its attach or restore
    /// names, which another program may have started: the user chose it, or a
    /// program in a terminal of the same server asked for it. Never says
    /// anything about another Tab, terminal or server.
    var isAgreed: Bool = false
    /// It may type in the terminal, not only watch it: now, or once the user takes control.
    var isAgreedToControl: Bool = false
    /// The user agreed that control moves here from another Tab of this Mac. Only for the first
    /// attach, and never saved, so a relaunch or a reconnect takes control from no Tab.
    var movesControlHere: Bool = false
    /// The terminal runs one command (`pane split --command`), so the Tab keeps its last output
    /// when that ends, as a local one does.
    var holdsAfterExit: Bool = false
    /// The terminal, on the same server, whose program opened this Tab with `pane split` or `tab new`, by the server's list.
    /// Only that one may have it closed. Nil for every other Tab.
    var openedFor: String? = nil
    /// For a terminal of a running Project: the user asked only to watch it.
    var watchesRunMember: Bool = false
    /// For a terminal of a running Project: the role that the Tab had when the
    /// layout was saved. A controller asks for control again where it is free.
    var restoredRole: TerminalRole? = nil
    /// Whether the server is told that programs may send this Tab requests.
    var acceptsProgramRequests = RemoteTerminalBridge.takesProgramRequests
    var localNetworkHint: @MainActor (String) -> RemoteLocalNetworkHint? = { RemoteLocalNetworkHint.forServer(pin: $0) }
    /// Opens web links on this Mac; a seam for tests.
    var linkOpener: any URLOpening = NSWorkspace.shared
    /// Finds where a localhost link from the server opens; a seam for tests.
    var localhostResolver: any RemoteLocalhostResolving = RemoteLocalhostResolver.shared

    public init(server: RemoteServerRef, request: RemoteTerminalRequest) {
        self.server = server
        self.request = request
        network = .shared
    }

    init(server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel, clock: any SchedulingClock) {
        self.server = server
        self.request = request
        self.channel = channel
        self.clock = clock
    }
}
