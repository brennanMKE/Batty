// main.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation

/// The other device of the remote loop, on the run's own test server (#1253, #1023):
///
///     remote-loop-holder [take] <client folder> <terminal id>
///     remote-loop-holder start <client folder> <project file>
///     remote-loop-holder add <client folder> <project file>
///
/// The client folder is one that `belfry-beta hosts pair --pin` has paired with that
/// server. The first form controls one terminal until it is ended. It takes control
/// only where nobody has it, or with `take` from whoever has it. It prints `controls` once
/// it has it, and `lost` if another client takes it.
///
/// The second starts a Project, as another Mac's Batty would, and prints one line of
/// JSON. The file has the Project's id, name, folder and Tabs. A Tab with a `program`
/// gets that instead of a login shell, so that nothing is typed into one; such
/// terminals are made one by one and then taken into a run.
///
/// The third makes a terminal for each Tab of the file in the Project's run, as ⌘T on
/// another Mac does (`RunJoin.labels` in BattyKit).
func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

struct ProjectFile: Decodable {
    struct Tab: Decodable {
        var title: String
        var command: String?
        var program: String?
    }

    var id: String
    var name: String
    var folder: String
    var tabs: [Tab]
}

struct Started: Encodable {
    var started: Bool
    var adopted: Bool
    var run: String
    var terminals: [String]
}

func start(_ file: ProjectFile, on client: BelfryClient) async throws -> Started {
    let tabs = file.tabs.map { BelfryProject.Tab(title: $0.title, command: $0.command) }
    let project = BelfryProject(id: file.id, name: file.name, folder: file.folder, tabs: tabs)
    var made: [CreateTerminalRequest] = []
    for (tab, saved) in zip(tabs, file.tabs) {
        guard let program = saved.program else { continue }
        made.append(CreateTerminalRequest(
            workingDirectory: file.folder, command: program, labels: [ProjectRuns.legacyProjectLabel: file.id, ProjectRuns.legacySlotLabel: tab.id],
            purpose: .interactive, client: "remote-loop", description: saved.title))
    }
    if !made.isEmpty {
        let results = try await client.createBatch(made).results
        guard results.allSatisfy({ $0.terminal != nil }) else {
            say("ended: a terminal couldn't be made")
            exit(1)
        }
    }
    let answer = try await client.startRun(file.id, RunStartRequest(
        definition: RunDefinition(inline: project.json), commandsHash: ProjectRuns.commandsHash(for: project), adopt: made.isEmpty ? nil : true,
        client: "remote-loop"))
    return Started(started: answer.started, adopted: answer.adopted, run: answer.run.id, terminals: answer.run.slots.compactMap(\.terminal))
}

struct Added: Encodable {
    var run: String
    var terminals: [String]
}

func add(_ file: ProjectFile, on client: BelfryClient) async throws -> Added {
    let run = try await client.run(file.id)
    var made: [String] = []
    for tab in file.tabs {
        let labels = [ProjectRuns.legacyProjectLabel: file.id, ProjectRuns.runLabel: run.id, ProjectRuns.slotLabel: UUID().uuidString.lowercased()]
        made.append(try await client.create(CreateTerminalRequest(
            workingDirectory: file.folder, command: tab.program, labels: labels, purpose: .interactive, client: "remote-loop", description: tab.title)).terminal.id)
    }
    return Added(run: run.id, terminals: made)
}

var arguments = Array(CommandLine.arguments.dropFirst())
let verb = arguments.first.flatMap { ["start", "add", "take"].contains($0) ? $0 : nil }
if verb != nil { arguments.removeFirst() }
guard arguments.count == 2 else {
    say("usage: remote-loop-holder [start | add | take] <client folder> <terminal id or project file>")
    exit(2)
}
do {
    let store = BelfryClientStore(folder: URL(fileURLWithPath: arguments[0], isDirectory: true))
    // Never any but a server of this Mac's own that the run has just started.
    guard let host = try store.hosts().preferred, host.name.hasPrefix("test-loop-"), host.url.host() == "127.0.0.1" else {
        say("no test server is paired here")
        exit(2)
    }
    let client = BelfryClient(baseURL: host.url, serverPin: host.pin, identity: try store.identity(name: "loop-second-device"))
    if verb == "start" || verb == "add" {
        let file = try JSONDecoder().decode(ProjectFile.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        let answer = verb == "add" ? try JSONEncoder().encode(await add(file, on: client)) : try JSONEncoder().encode(await start(file, on: client))
        say(String(decoding: answer, as: UTF8.self))
        exit(0)
    }
    for try await frame in client.stream(arguments[1], role: .controller, ifUncontrolled: verb != "take").frames {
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
