// RemoteTabSpec.swift

import Foundation

/// What a remote Tab is built from. `channel` and `clock` are seams for
/// tests; `controls` is the app's registry of live remote Tabs.
public struct RemoteTabSpec {
    public var server: RemoteServerRef
    public var request: RemoteTerminalRequest
    var channel: any RemoteGatewayChannel = GatewayClient.shared
    var clock: any SchedulingClock = SystemClock()
    var controls: RemoteControlRegistry? = nil

    public init(server: RemoteServerRef, request: RemoteTerminalRequest) {
        self.server = server
        self.request = request
    }

    init(server: RemoteServerRef, request: RemoteTerminalRequest, channel: any RemoteGatewayChannel, clock: any SchedulingClock) {
        self.server = server
        self.request = request
        self.channel = channel
        self.clock = clock
    }
}
