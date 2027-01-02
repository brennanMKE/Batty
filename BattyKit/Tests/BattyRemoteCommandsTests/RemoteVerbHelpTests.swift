// RemoteVerbHelpTests.swift

import BattyCLICore
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteVerbHelpTests {
    private static let page = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/BattyKit/Help/14-remote-terminals.md", directoryHint: .notDirectory)

    private static let places: [String: RemoteTerminalPlace] = [
        "Reaches your Mac": .client, "Acts on the server": .host, "Works as usual": .local, "Refused": .refused,
    ]

    @Test func helpTableMatchesTheTable() throws {
        let lines = try String(contentsOf: Self.page, encoding: .utf8).components(separatedBy: "\n")
        let header = try #require(lines.firstIndex { $0.hasPrefix("| Command | In a remote terminal |") })
        let verbs = CapabilitiesCommand.verbs(flags: MCPToolGroupsFixtures.remoteOn).map(\.name)
        var documented: [String: RemoteTerminalPlace] = [:]
        for row in lines[(header + 2)...].prefix(while: { $0.hasPrefix("|") }) {
            let cells = row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            try #require(cells.count == 3, "\(row)")
            let place = try #require(Self.places[cells[1]], "\(row)")
            let parts = cells[0].components(separatedBy: "`")
            for command in stride(from: 1, to: parts.count, by: 2).map({ parts[$0] }) {
                let path = String(command.trimmingPrefix("batty "))
                let named = path == "server" ? verbs.filter { $0.hasPrefix("server ") } : [path]
                for verb in named {
                    #expect(documented.updateValue(place, forKey: verb) == nil, "\(verb) is listed twice")
                }
            }
        }
        #expect(documented == Dictionary(uniqueKeysWithValues: verbs.map { ($0, RemoteVerbTable.place(for: $0)) }))
    }
}
