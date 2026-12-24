// main.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation

/// The other device of the remote loop's `unshown-elsewhere` (#1253): controls one
/// terminal of the run's own test server until it is ended.
///
///     remote-loop-holder <client folder> <terminal id>
///
/// The client folder is one that `belfry-beta hosts pair --pin` has paired with that
/// server. Takes control only where nobody has it. Prints `controls` once it has it,
/// and `lost` if another client takes it.
func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

guard CommandLine.arguments.count == 3 else {
    say("usage: remote-loop-holder <client folder> <terminal id>")
    exit(2)
}
do {
    let store = BelfryClientStore(folder: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    // Never any but a server of this Mac's own that the run has just started.
    guard let host = try store.hosts().preferred, host.name.hasPrefix("test-loop-"), host.url.host() == "127.0.0.1" else {
        say("no test server is paired here")
        exit(2)
    }
    let client = BelfryClient(baseURL: host.url, serverPin: host.pin, identity: try store.identity(name: "loop-second-device"))
    for try await frame in client.stream(CommandLine.arguments[2], role: .controller, ifUncontrolled: true).frames {
        switch frame {
        case .replayEnd: say("controls")
        case .role(.observer): say("lost")
        default: break
        }
    }
    say("ended")
} catch {
    say("ended: \(error)")
}
exit(1)
