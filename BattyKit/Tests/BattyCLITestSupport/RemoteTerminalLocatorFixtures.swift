// RemoteTerminalLocatorFixtures.swift

@testable import BattyCLICore
import Darwin

nonisolated enum RemoteTerminalLocatorFixtures {
    /// Processes 100, 101, … from the command up to its oldest parent.
    static func table(_ chain: [(name: String, device: String?)]) -> (pid_t) -> ProcessEntry? {
        { pid in
            let index = Int(pid) - 100
            guard chain.indices.contains(index) else { return nil }
            return ProcessEntry(parent: index + 1 < chain.count ? pid + 1 : 1, device: chain[index].device, name: chain[index].name)
        }
    }
}
