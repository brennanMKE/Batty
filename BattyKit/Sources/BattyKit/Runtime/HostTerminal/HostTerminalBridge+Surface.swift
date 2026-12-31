// HostTerminalBridge+Surface.swift

import Foundation
import GhosttyTerminal
import HostProtocol
import BattyHostTerminals

extension InMemoryTerminalSession: HostSurfaceSink {}

nonisolated extension HostTerminalBridge {
    /// A live bridge and the `InMemoryTerminalSession` its surface uses.
    static func makeLive(tabID: UUID, inputs: HostSpawnInputs, transport: any TerminalTransport, mode: Mode = .start, fallback: (@Sendable () -> any TerminalTransport)? = nil) -> (HostTerminalBridge, InMemoryTerminalSession) {
        let bridge = HostTerminalBridge(tabID: tabID, inputs: inputs, transport: transport, mode: mode, fallback: fallback)
        let session = InMemoryTerminalSession(
            write: { [weak bridge] data in bridge?.handleWrite(data) },
            resize: { [weak bridge] viewport in bridge?.handleResize(viewport) }
        )
        bridge.setSink(session)
        return (bridge, session)
    }

    func handleResize(_ viewport: InMemoryTerminalViewport) {
        handleResize(cols: viewport.columns, rows: viewport.rows, xpixel: UInt16(clamping: viewport.widthPixels), ypixel: UInt16(clamping: viewport.heightPixels))
    }
}
