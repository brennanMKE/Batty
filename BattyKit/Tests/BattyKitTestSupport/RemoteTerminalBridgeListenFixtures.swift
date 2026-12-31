// RemoteTerminalBridgeListenFixtures.swift

import BattyChannelCore
@testable import BattyKit
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol

nonisolated extension FakeRemoteChannel.Open {
    /// A replay of `text` that starts at the output offset `start`, and its end.
    func replay(_ text: String, start: UInt64 = 0) {
        let data = Data(text.utf8)
        events(.frame(.replayPosition(ReplayPosition(start: start, end: start + UInt64(data.count), truncated: false, droppedBytes: 0))))
        if !data.isEmpty { events(.frame(.replay(data))) }
        events(.frame(.replayEnd))
    }
}
