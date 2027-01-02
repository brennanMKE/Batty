// RemoteNotifyFixture.swift

import BattyCLICore
@testable import BattyCLITestSupport
import Darwin
import Foundation
@testable import batty

/// A `RemoteNotify` whose process table, tmux and writer are all invented.
nonisolated final class RemoteNotifyFixture {
    typealias Chain = [(name: String, device: String?)]
    static let agent: Chain = [("batty", nil), ("zsh", nil), ("claude", "fake12"), ("belfry-host", nil)]
    static let tmux: Chain = [("batty", "fake12"), ("zsh", "fake12"), ("tmux", nil)]
    static let screen: Chain = [("batty", "fake12"), ("zsh", "fake12"), ("SCREEN", nil)]
    static let detached: Chain = [("batty", nil), ("node", nil)]

    var chain: Chain = agent
    var environment = AgentContextNoteFixtures.belfry
    var context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
    var tmuxAnswer: String?
    var writeError: String?
    private(set) var writes: [(data: Data, path: String)] = []
    private(set) var tmuxQueries: [[String]] = []
    private(set) var reads = 0

    func make() -> RemoteNotify {
        let table = RemoteTerminalLocatorFixtures.table(chain)
        return RemoteNotify(
            context: context, environment: environment, own: .prod, processID: 100,
            processTable: { pid in
                self.reads += 1
                return table(pid)
            },
            tmux: { arguments in
                self.tmuxQueries.append(arguments)
                return self.tmuxAnswer
            },
            write: { data, path throws(TerminalDeviceWriter.WriteError) in
                if let reason = self.writeError { throw TerminalDeviceWriter.WriteError(reason: reason) }
                self.writes.append((data, path))
            })
    }

    func failure(title: String = "Done", tab: String? = nil) -> String? {
        do throws(RemoteNotify.Failure) {
            _ = try make().send(title: title, body: nil, tab: tab)
            return nil
        } catch {
            return error.message
        }
    }
}
