// CommandRunTestSupport.swift

import Foundation
import Testing
@testable import BattyKit

extension TabRuntime {
    /// The token the rendered `-c` wrapper carries.
    func renderedExitToken() throws -> UUID {
        let line = try #require(terminal.renderedConfig.split(separator: "\n").map(String.init).first { $0.hasPrefix("command = ") })
        let range = try #require(line.range(of: "batty-exit-"))
        return try #require(UUID(uuidString: String(line[range.upperBound...].prefix(36))))
    }

    /// Sends the wrapper's own exit report, as the shell would.
    func reportWrappedExit(_ status: String) throws {
        sendExitReport(token: try renderedExitToken(), status: status)
    }

    /// Sends an exit report with any token, as the title libghostty reports.
    func sendExitReport(token: UUID, status: String) {
        terminalDelegate.terminalDidChangeTitle(CommandExitNotice.reportText(token: token, status: status))
    }

    /// The report as an older Batty's wrapper sends it, as OSC 777.
    func sendOldExitReport(token: UUID, status: String) {
        terminalDelegate.terminalDidRequestDesktopNotification(title: "batty-exit-\(token.uuidString)", body: status)
    }

    /// Marks a `-c` Tab's command running, as mounting its surface does.
    func startWrappedCommand() {
        terminalDelegate.surfaceDidAttach()
    }
}
