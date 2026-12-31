// TypedProgram.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
@testable import BattyKit
@testable import BattyHostTerminals

/// Tabs on a fake terminal helper with a fake process table: a zsh, with
/// `program` typed into it and in front, or at its prompt.
@MainActor
enum TypedProgram {
    static let helper: pid_t = 100_300

    static func table(program: String?, shell: String = "zsh", shellArguments: [String]? = ["-zsh"]) -> FakeProcessTable {
        let table = FakeProcessTable(tabID: UUID())
        table.hostPid = helper
        table.endJob(FakeProcessTable.jobLeader)
        table.records[FakeProcessTable.shell]?.ppid = helper
        table.records[FakeProcessTable.shell]?.name = shell
        table.arguments[FakeProcessTable.shell] = shellArguments
        if let program { table.startJob(FakeProcessTable.jobLeader, name: program) }
        return table
    }

    static func tab(program: String?) -> TabRuntime {
        tab(table: table(program: program))
    }

    static func tab(table: FakeProcessTable, shellPID: pid_t? = FakeProcessTable.shell, mode: HostTerminalBridge.Mode = .start) -> TabRuntime {
        let transport = FakeTransport()
        transport.shellPID = shellPID
        return TabRuntime(
            hostBridgeFactory: HostBridgeFactory { tabID, inputs in
                HostTerminalBridge.makeLive(tabID: tabID, inputs: inputs, transport: transport, mode: mode)
            },
            processTable: table
        )
    }

    static func table(of tab: TabRuntime) -> FakeProcessTable {
        tab.processTable as! FakeProcessTable
    }
}
