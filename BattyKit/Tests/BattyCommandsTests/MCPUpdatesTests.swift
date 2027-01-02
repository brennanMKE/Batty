// MCPUpdatesTests.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import os
import Testing
@testable import batty

/// Answers each run with `reply`, and keeps what was run.
private nonisolated final class AnsweringRunner: MCPToolRunner {
    let calls = OSAllocatedUnfairLock<[[String]]>(initialState: [])
    private let reply: @Sendable ([String]) async -> MCPToolRunResult

    init(_ reply: @escaping @Sendable ([String]) async -> MCPToolRunResult) { self.reply = reply }

    func run(_ arguments: [String]) async -> MCPToolRunResult {
        calls.withLock { $0.append(arguments) }
        return await reply(arguments)
    }

    var ran: [[String]] { calls.withLock { $0 } }
}

/// Holds whoever waits until it is opened.
private nonisolated struct Gate {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }

    func open() { continuation.finish() }
    func wait() async { for await _ in stream {} }
}

/// A `batty` whose `capabilities` ends only when it is stopped.
private nonisolated struct StuckDescriptionRunner: MCPToolRunner {
    let asked = Gate()
    private let stopped = Gate()
    let result: MCPToolRunResult

    init(result: MCPToolRunResult) { self.result = result }

    func run(_ arguments: [String]) async -> MCPToolRunResult {
        guard arguments == ["capabilities", "--json"] else { return result }
        asked.open()
        await withTaskCancellationHandler { await stopped.wait() } onCancel: { stopped.open() }
        return MCPToolRunResult(exitCode: 143, stdout: "", stderr: "", signal: 15)
    }
}

@Suite(.timeLimit(.minutes(2)))
nonisolated struct MCPUpdatesTests {
    private static let remote = AgentContextNoteFixtures.belfry.merging(["BELFRY_SOCKET": "/nowhere/s", "BELFRY_STATUS_SECRET": "s3cret"]) { $1 }
    private static let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-code"}}}"#
    private static let ok = MCPToolRunResult(exitCode: 0, stdout: "{}\n", stderr: "")

    private static func file(_ number: UInt64) -> ExecutableIdentity {
        ExecutableIdentity(device: 1, inode: number, size: 1, modifiedSeconds: 1, modifiedNanoseconds: 0)
    }

    private static func list(_ id: Int) -> String { #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/list"}"# }

    private static func call(_ id: Int, _ name: String = "id", _ arguments: String = "{}") -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#
    }

    private func names(_ reply: MCPJSONValue) -> Set<String> {
        guard case let .array(tools)? = reply["result"]?["tools"] else { return [] }
        return Set(tools.compactMap { $0["name"]?.stringValue })
    }

    private func texts(_ reply: MCPJSONValue) -> [String] {
        guard case let .array(content)? = reply["result"]?["content"] else { return [] }
        return content.compactMap { $0["text"]?.stringValue }
    }

    private static func text(_ payload: CapabilitiesPayload) throws -> String { try CapabilitiesCommand.jsonText(payload) }

    /// `capabilities --json` of another version, with one more verb.
    private static func newer(_ version: String = "1.6.12") throws -> String {
        let now = CapabilitiesCommand.buildPayload(flags: MCPToolGroupsTests.remoteOn)
        let extra = CapabilitiesVerbPayload(
            name: "later verb", abstract: "Later.", aliases: [], inputSchema: now.verbs[0].inputSchema, annotations: now.verbs[0].annotations, remoteTerminal: .client)
        return try text(CapabilitiesPayload(cliVersion: version, verbs: now.verbs + [extra], exitCodes: now.exitCodes, jsonSchemaDialect: now.jsonSchemaDialect))
    }

    private static func isDescription(_ arguments: [String]) -> Bool { arguments == ["capabilities", "--json"] }

    // MARK: - At the start

    @Test func initializeWaitsForHello() async throws {
        let older = try RemoteClientToolsFixtures.tools(RemoteClientToolsFixtures.answering(RemoteClientToolsFixtures.older))
        let (asked, answer, never) = (Gate(), Gate(), Gate())
        let updates = MCPUpdates(askClient: { asked.open(); await answer.wait(); return older }, limit: { await never.wait() }, identity: { nil })
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), flags: MCPToolGroupsTests.remoteOn, environment: Self.remote, updates: updates) { harness in
            await asked.wait()
            harness.send(Self.initialize)
            harness.send(Self.list(2))
            // Input is read all the while.
            harness.send(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
            #expect(try await harness.reply("ping")["id"] == .int(3))
            answer.open()
            let reply = try await harness.reply("initialize")
            #expect(reply["id"] == .int(1))
            let instructions = try #require(reply["result"]?["instructions"]?.stringValue)
            #expect(instructions.contains("Batty 1.6.10 on MacBook is too old for some commands"))
            let listed = try await harness.reply("tools/list")
            #expect(listed["id"] == .int(2))
            #expect(names(listed).isSuperset(of: ["id", "pane_split", "project_create", "notify"]))
            #expect(names(listed).isDisjoint(with: ["tab_new", "new", "bell_list"]))
            never.open()
        }
    }

    @Test func initializeGoesOnWithoutAnAnswer() async throws {
        let older = try RemoteClientToolsFixtures.tools(RemoteClientToolsFixtures.answering(RemoteClientToolsFixtures.older))
        let (limit, answer) = (Gate(), Gate())
        let updates = MCPUpdates(askClient: { await answer.wait(); return older }, limit: { await limit.wait() }, identity: { nil })
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), flags: MCPToolGroupsTests.remoteOn, environment: Self.remote, updates: updates) { harness in
            harness.send(Self.initialize)
            limit.open()
            #expect(try await harness.reply("initialize")["id"] == .int(1))
            harness.send(Self.list(2))
            let list1 = try await names(harness.reply("tools/list"))
            #expect(list1.isSuperset(of: ["id", "tab_new", "new", "bell_list"]))
            // An answer after that still corrects the list.
            answer.open()
            #expect(try await harness.reply("list_changed")["method"] == .string("notifications/tools/list_changed"))
            harness.send(Self.list(3))
            let list2 = try await names(harness.reply("tools/list"))
            #expect(!list2.contains("tab_new"))
        }
    }

    @Test func aSleepingMacListsEverythingAndSaysWhy() async throws {
        let asleep = try RemoteClientToolsFixtures.tools(ScriptedChannelTransport(.noClient))
        let updates = MCPUpdates(askClient: { asleep }, limit: {}, identity: { nil })
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), flags: MCPToolGroupsTests.remoteOn, environment: Self.remote, updates: updates) { harness in
            harness.send(Self.list(1))
            let list3 = try await names(harness.reply("tools/list"))
            #expect(list3.isSuperset(of: ["id", "tab_new", "new", "bell_list"]))
        }
    }

    /// The last request of a client that closes its end is answered all the same. The end cancels
    /// a call, which tells the test that the server has seen it.
    @Test func aWaitingInitializeIsAnsweredAfterTheEndOfInput() async throws {
        let limit = Gate()
        let runner = SuspendingRunner()
        let updates = MCPUpdates(askClient: { await limit.wait(); return nil }, limit: { await limit.wait() }, identity: { nil })
        let harness = MCPHarness(runner: runner, flags: MCPToolGroupsTests.remoteOn, environment: Self.remote, updates: updates)
        harness.send(Self.initialize)
        harness.send(Self.call(2))
        try await harness.awaitSignal(runner.started, "the call")
        try harness.input.fileHandleForWriting.close()
        try await harness.awaitSignal(runner.cancelled, "the end of input")
        limit.open()
        let reply = try await harness.reply("initialize")
        #expect(reply["id"] == .int(1))
        await harness.close()
    }

    // MARK: - After an update of batty

    @Test(arguments: [[:], remote])
    func anUpdatedFileReloadsTheCatalogOnceAndSaysSo(environment: [String: String]) async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let newer = try Self.newer()
        let runner = AnsweringRunner { Self.isDescription($0) ? MCPToolRunResult(exitCode: 0, stdout: newer, stderr: "") : Self.ok }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } })
        try await MCPHarness.withHarness(runner: runner, flags: MCPToolGroupsTests.remoteOn, environment: environment, updates: updates) { harness in
            harness.send(Self.call(1))
            #expect(try await texts(harness.reply("a call before the update")) == ["{}\n"])
            current.withLock { $0 = Self.file(2) }
            harness.send(Self.call(2))
            #expect(try await harness.reply("list_changed")["method"] == .string("notifications/tools/list_changed"))
            #expect(try await texts(harness.reply("the call after the update")) == ["{}\n", "Batty was updated to 1.6.12; the tool list was reloaded."])
            // The new verb can be called and is listed.
            harness.send(Self.call(3, "later_verb"))
            #expect(try await texts(harness.reply("the new tool")) == ["{}\n"])
            harness.send(Self.list(4))
            let list4 = try await names(harness.reply("tools/list"))
            #expect(list4.contains("later_verb"))
        }
        #expect(runner.ran.filter(Self.isDescription).count == 1)
    }

    @Test func aListAfterAnUpdateIsTheNewOne() async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let newer = try Self.newer()
        let runner = AnsweringRunner { _ in MCPToolRunResult(exitCode: 0, stdout: newer, stderr: "") }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
            _ = try await harness.reply("ping")
            current.withLock { $0 = Self.file(2) }
            harness.send(Self.list(2))
            _ = try await harness.reply("list_changed")
            let list5 = try await names(harness.reply("tools/list"))
            #expect(list5.contains("later_verb"))
        }
    }

    /// The old list stays, the call runs, and the next call tries again.
    @Test func aHalfCopiedFileKeepsTheOldCatalog() async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let newer = try Self.newer()
        let isWhole = OSAllocatedUnfairLock(initialState: false)
        let runner = AnsweringRunner { arguments in
            guard Self.isDescription(arguments) else { return Self.ok }
            return isWhole.withLock { $0 } ? MCPToolRunResult(exitCode: 0, stdout: newer, stderr: "") : MCPToolRunResult(exitCode: 0, stdout: "{\"cliVer", stderr: "")
        }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            harness.send(Self.call(1))
            _ = try await harness.reply("a call before the update")
            current.withLock { $0 = Self.file(2) }
            harness.send(Self.call(2))
            #expect(try await texts(harness.reply("a call during the copy")) == ["{}\n"])
            isWhole.withLock { $0 = true }
            harness.send(Self.call(3))
            _ = try await harness.reply("list_changed")
            let after = try await texts(harness.reply("a call after the copy"))
            #expect(after.count == 2)
        }
    }

    /// A `batty` whose description this one can't read doesn't slow every call down for days.
    @Test func anUnreadableFileIsTriedOnlyAFewTimes() async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let runner = AnsweringRunner { Self.isDescription($0) ? MCPToolRunResult(exitCode: 1, stdout: "", stderr: "") : Self.ok }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            harness.send(Self.call(1))
            _ = try await harness.reply("a call before the update")
            current.withLock { $0 = Self.file(2) }
            for id in 2...7 {
                harness.send(Self.call(id))
                #expect(try await texts(harness.reply("call \(id)")) == ["{}\n"])
            }
            #expect(runner.ran.filter(Self.isDescription).count == MCPServer.reloadTries)
            // Another file is another update.
            current.withLock { $0 = Self.file(3) }
            harness.send(Self.call(8))
            _ = try await harness.reply("call 8")
        }
        #expect(runner.ran.filter(Self.isDescription).count == MCPServer.reloadTries + 1)
    }

    /// A replaced file that never ends holds a call up only for a while.
    @Test func aFileThatNeverDescribesItselfIsGivenUp() async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let (runner, limit) = (StuckDescriptionRunner(result: Self.ok), Gate())
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } }, reloadLimit: { await limit.wait() })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            harness.send(Self.call(1))
            _ = try await harness.reply("a call before the update")
            current.withLock { $0 = Self.file(2) }
            harness.send(Self.call(2))
            await runner.asked.wait()
            limit.open()
            #expect(try await texts(harness.reply("the call after the update")) == ["{}\n"])
        }
    }

    /// After the end of input nothing would end a reload.
    @Test func aListThatWaitedPastTheEndOfInputReloadsNothing() async throws {
        let current = OSAllocatedUnfairLock(initialState: Self.file(1))
        let (runner, limit) = (SuspendingRunner(), Gate())
        let updates = MCPUpdates(askClient: { await limit.wait(); return nil }, limit: { await limit.wait() }, identity: { current.withLock { $0 } })
        let harness = MCPHarness(runner: runner, flags: MCPToolGroupsTests.remoteOn, environment: Self.remote, updates: updates)
        harness.send(Self.list(1))
        harness.send(Self.call(2))
        try await harness.awaitSignal(runner.started, "the call")
        try harness.input.fileHandleForWriting.close()
        try await harness.awaitSignal(runner.cancelled, "the end of input")
        current.withLock { $0 = Self.file(2) }
        limit.open()
        #expect(try await harness.reply("tools/list")["id"] == .int(1))
        await harness.close()
    }

    @Test func anUnchangedFileRunsNothingExtra() async throws {
        let runner = AnsweringRunner { _ in Self.ok }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { Self.file(1) })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            for id in 1...3 {
                harness.send(Self.call(id))
                let reply = try await harness.reply("call")
                #expect(texts(reply) == ["{}\n"])
            }
        }
        #expect(runner.ran == Array(repeating: ["id", "--json"], count: 3))
    }

    /// While the file is away in the middle of an update there is nothing to read.
    @Test func aMissingFileIsNoUpdate() async throws {
        let current = OSAllocatedUnfairLock<ExecutableIdentity?>(initialState: Self.file(1))
        let runner = AnsweringRunner { _ in Self.ok }
        let updates = MCPUpdates(askClient: nil, limit: {}, identity: { current.withLock { $0 } })
        try await MCPHarness.withHarness(runner: runner, updates: updates) { harness in
            harness.send(Self.call(1))
            _ = try await harness.reply("call")
            current.withLock { $0 = nil }
            harness.send(Self.call(2))
            _ = try await harness.reply("call")
        }
        #expect(runner.ran == Array(repeating: ["id", "--json"], count: 2))
    }

    // MARK: - After a change on the user's Mac

    @Test func capabilitiesThatDifferChangeTheList() async throws {
        let transport = try RemoteClientToolsFixtures.answering(RemoteClientToolsFixtures.older)
        let older = try RemoteClientToolsFixtures.tools(transport)
        let described = try Self.text(CapabilitiesCommand.buildPayload(flags: MCPToolGroupsTests.remoteOn, client: older))
        let asleep = try RemoteClientToolsFixtures.tools(ScriptedChannelTransport(.noClient))
        let undescribed = try Self.text(CapabilitiesCommand.buildPayload(flags: MCPToolGroupsTests.remoteOn, client: asleep))
        let status = try #require(RemoteClientStatus.report(environment: AgentContextNoteFixtures.belfry, channel: RemoteClientToolsFixtures.answering(ChannelVerb.allCases, app: "Batty/1.6.11")))
        let all = String(decoding: try JSONEncoder().encode(status.payload), as: UTF8.self)
        let output = OSAllocatedUnfairLock(initialState: described)
        let runner = AnsweringRunner { _ in MCPToolRunResult(exitCode: 0, stdout: output.withLock { $0 }, stderr: "") }
        try await MCPHarness.withHarness(runner: runner, flags: MCPToolGroupsTests.remoteOn, environment: Self.remote) { harness in
            harness.send(Self.initialize)
            _ = try await harness.reply("initialize")
            harness.send(Self.call(2, "capabilities"))
            #expect(try await harness.reply("list_changed")["method"] == .string("notifications/tools/list_changed"))
            _ = try await harness.reply("capabilities")
            // The same again changes nothing, and neither does a Mac that sleeps now.
            harness.send(Self.call(3, "capabilities"))
            #expect(try await harness.reply("capabilities again")["id"] == .int(3))
            output.withLock { $0 = undescribed }
            harness.send(Self.call(4, "capabilities"))
            #expect(try await harness.reply("capabilities without an answer")["id"] == .int(4))
            harness.send(Self.list(5))
            let list6 = try await names(harness.reply("tools/list"))
            #expect(!list6.contains("tab_new"))
            // The user updated their Batty.
            output.withLock { $0 = all }
            harness.send(Self.call(6, "status"))
            _ = try await harness.reply("list_changed")
            _ = try await harness.reply("status")
            harness.send(Self.list(7))
            let list7 = try await names(harness.reply("tools/list"))
            #expect(list7.contains("tab_new"))
        }
    }

    // MARK: - The file

    @Test func aReplacedFileHasAnotherIdentity() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (file, link) = (folder.appending(path: "batty"), folder.appending(path: "link"))
        #expect(ExecutableIdentity.read(file) == nil)
        try Data("one".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let first = try #require(ExecutableIdentity.read(link))
        #expect(ExecutableIdentity.read(file) == first)
        try Data("two".utf8).write(to: file, options: .atomic)
        #expect(ExecutableIdentity.read(link) != first)
    }
}
