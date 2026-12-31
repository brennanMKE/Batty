// HostTerminalBridgeDetachTests.swift

@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

nonisolated struct HostTerminalBridgeDetachTests {
    private let tabID = UUID()

    private func inputs(paneID: UUID? = nil) -> HostSpawnInputs {
        HostSpawnInputs(tabID: tabID, paneID: paneID, sessionID: nil, commandOverride: nil, shell: "/bin/zsh", workingDirectory: "/tmp", baseEnvironment: ["PATH": "/bin"], resourcesDirectory: nil, homeDirectory: "/Users/me", bundlePath: "/App.app", cursorBlink: true, termProgramVersion: "v")
    }

    @Test func nothingIsSentAfterADetach() {
        let transport = FakeTransport(keepsRunningAfterQuit: true)
        do {
            let (bridge, _) = HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs(), transport: transport, mode: .restore)
            bridge.handleResize(cols: 80, rows: 24, xpixel: 0, ypixel: 0)
            bridge.detach()
            bridge.resolveRestore(.attach)
            bridge.handleResize(cols: 90, rows: 24, xpixel: 0, ypixel: 0)
            bridge.handleWrite(Data("x".utf8))
            bridge.close()
        }
        #expect(transport.calls == [.detach])
    }
}
