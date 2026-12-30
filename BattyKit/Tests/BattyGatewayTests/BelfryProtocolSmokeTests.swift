// BelfryProtocolSmokeTests.swift

import BelfryProtocol
import Foundation
import Testing

struct BelfryProtocolSmokeTests {
    @Test func streamFrameRoundTrips() throws {
        let frame = StreamFrame.geometry(TerminalGrid(columns: 80, rows: 24))
        #expect(try StreamFrame(decoding: frame.encoded()) == frame)
        #expect(BelfryProtocolVersion.supported.contains(BelfryProtocolVersion.current))
    }
}
