// MCPServerTests.swift

import BattyXPCCore
import Foundation
import HostProtocol
import os
import BattyCLICore
import Testing
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
@testable import batty

/// Feeds newline-delimited output from a pipe as an `AsyncStream`, driven by
/// the handle's readability events.
nonisolated final class PipeLineReader: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var buffer = Data()
    let lines: AsyncStream<String>
    private var iterator: AsyncStream<String>.Iterator

    init(_ handle: FileHandle) {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lines = stream
        iterator = stream.makeAsyncIterator()
        handle.readabilityHandler = { [lock] fileHandle in
            let data = fileHandle.availableData
            if data.isEmpty {
                fileHandle.readabilityHandler = nil
                continuation.finish()
                return
            }
            let complete: [String] = lock.withLock {
                var found: [String] = []
                self.buffer.append(data)
                while let newline = self.buffer.firstIndex(of: 0x0A) {
                    found.append(String(decoding: self.buffer[self.buffer.startIndex..<newline], as: UTF8.self))
                    self.buffer.removeSubrange(self.buffer.startIndex...newline)
                }
                return found
            }
            for line in complete { continuation.yield(line) }
        }
    }

    /// `nil` at end of file or when `bound` passes first.
    func next(bound: TimeInterval = TestBounds.hangGuard) async -> String? {
        await awaitBoundedValue(bound: bound) { await self.nextLine() }.flatMap { $0 }
    }

    private func nextLine() async -> String? {
        await iterator.next()
    }
}

nonisolated struct ScriptedRunner: MCPToolRunner {
    let result: MCPToolRunResult
    let calls = OSAllocatedUnfairLock<[[String]]>(initialState: [])

    func run(_ arguments: [String]) async -> MCPToolRunResult {
        calls.withLock { $0.append(arguments) }
        return result
    }
}

/// Suspends until cancelled, signalling when it starts and when it sees the cancellation.
nonisolated final class SuspendingRunner: MCPToolRunner, @unchecked Sendable {
    let started: AsyncStream<Void>
    let cancelled: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation
    private let cancelledContinuation: AsyncStream<Void>.Continuation

    init() {
        (started, startedContinuation) = AsyncStream<Void>.makeStream()
        (cancelled, cancelledContinuation) = AsyncStream<Void>.makeStream()
    }

    func run(_ arguments: [String]) async -> MCPToolRunResult {
        let (wait, waitContinuation) = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            startedContinuation.yield()
            for await _ in wait {}
        } onCancel: {
            waitContinuation.finish()
        }
        cancelledContinuation.yield()
        return MCPToolRunResult(exitCode: 143, stdout: "", stderr: "")
    }
}

nonisolated struct MCPHarness {
    let input = Pipe()
    let output = Pipe()
    let reader: PipeLineReader
    let serving: Task<Void, Never>

    /// Asks no Batty, and the file stays as it is.
    static var nothingChanges: MCPUpdates { MCPUpdates(askClient: nil, limit: {}, identity: { nil }) }

    init(runner: MCPToolRunner, flags: FeatureFlags = MCPToolCatalogTests.flagOn, environment: [String: String] = [:], startupGroups: Set<MCPToolGroup> = [], updates: MCPUpdates = Self.nothingChanges) {
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: flags))
        let server = MCPServer(
            catalog: catalog,
            runner: runner,
            serverName: "batty",
            serverVersion: "1.5.0",
            startupGroups: startupGroups,
            remoteTerminal: AgentContextNote.resolve(environment: environment).isRemoteTerminal,
            hasChannel: BelfryTerminalContext.hasChannel(in: environment),
            updates: updates,
            instructions: { MCPInstructions.text(environment: environment, listing: $0, client: $1, cliName: "batty") }
        )
        SIGPIPESuppression.apply(to: input.fileHandleForWriting.fileDescriptor)
        SIGPIPESuppression.apply(to: output.fileHandleForWriting.fileDescriptor)
        reader = PipeLineReader(output.fileHandleForReading)
        let inputHandle = input.fileHandleForReading
        let outputHandle = output.fileHandleForWriting
        serving = Task.detached {
            await server.serve(input: inputHandle, output: outputHandle)
        }
    }

    func send(_ line: String) {
        input.fileHandleForWriting.write(Data((line + "\n").utf8))
    }

    func sendRaw(_ bytes: Data) {
        input.fileHandleForWriting.write(bytes)
    }

    func reply(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> MCPJSONValue {
        let line = try #require(await reader.next(), "no reply for \(step) within \(TestBounds.hangGuard)s", sourceLocation: sourceLocation)
        return try JSONDecoder().decode(MCPJSONValue.self, from: Data(line.utf8))
    }

    func awaitSignal(_ stream: AsyncStream<Void>, _ step: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let signalled = await awaitBoundedValue { () -> Bool in
            for await _ in stream { return true }
            return false
        }
        try #require(signalled == true, "no signal for \(step) within \(TestBounds.hangGuard)s", sourceLocation: sourceLocation)
    }

    /// Idempotent: closes input, awaits the serve loop, then closes output.
    func close() async {
        try? input.fileHandleForWriting.close()
        let serving = serving
        let returned = await awaitBounded { await serving.value }
        if !returned {
            Issue.record("serve did not return after input closed")
            serving.cancel()
        }
        try? output.fileHandleForWriting.close()
    }

    static func withHarness<T>(
        runner: MCPToolRunner,
        flags: FeatureFlags = MCPToolCatalogTests.flagOn,
        environment: [String: String] = [:],
        startupGroups: Set<MCPToolGroup> = [],
        updates: MCPUpdates = nothingChanges,
        _ body: (MCPHarness) async throws -> T
    ) async throws -> T {
        let harness = MCPHarness(runner: runner, flags: flags, environment: environment, startupGroups: startupGroups, updates: updates)
        do {
            let value = try await body(harness)
            await harness.close()
            return value
        } catch {
            await harness.close()
            throw error
        }
    }
}

@Suite(.timeLimit(.minutes(2)))
nonisolated struct MCPServerTests {
    static let ok = MCPToolRunResult(exitCode: 0, stdout: "{\"paneID\":\"P\"}\n", stderr: "")

    private func text(_ reply: MCPJSONValue) -> String? {
        guard case let .array(content)? = reply["result"]?["content"] else { return nil }
        return content.first?["text"]?.stringValue
    }

    @Test func initializeEchoesASupportedProtocolVersionAndAdvertisesTools() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
            let reply = try await harness.reply("initialize")
            #expect(reply["id"] == .int(1))
            #expect(reply["result"]?["protocolVersion"] == .string("2025-06-18"))
            #expect(reply["result"]?["capabilities"]?["tools"]?["listChanged"] == .bool(true))
            #expect(reply["result"]?["serverInfo"]?["name"] == .string("batty"))
        }
    }

    static let sessionID = "11111111-1111-1111-1111-111111111111"
    static let tabID = "22222222-2222-2222-2222-222222222222"
    static let paneID = "33333333-3333-3333-3333-333333333333"
    static let inBatty = [
        BattyContextEnvironmentKey.sessionID.rawValue: sessionID,
        BattyContextEnvironmentKey.tabID.rawValue: tabID,
        BattyContextEnvironmentKey.paneID.rawValue: paneID,
    ]

    private func initializeInstructions(environment: [String: String]) async throws -> String {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: environment) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
            let reply = try await harness.reply("initialize")
            return try #require(reply["result"]?["instructions"]?.stringValue)
        }
    }

    @Test func initializeInstructionsNameSessionTabAndPaneInBatty() async throws {
        let text = try await initializeInstructions(environment: Self.inBatty)
        for needle in [Self.sessionID, Self.tabID, Self.paneID, "terminal Pane of Batty", "`pane_split`", "`server_start`", "`notify`", "`session_remind`", "`batty_tools`"] {
            #expect(text.contains(needle), "missing \(needle)")
        }
        #expect(!text.contains("not running in a Batty Pane"))
    }

    @Test func initializeInstructionsOutsideBattySayNotAndNameNoIDs() async throws {
        let text = try await initializeInstructions(environment: [:])
        #expect(text.contains("not running in a Batty Pane"))
        #expect(text.contains("`pane_split`"))
        for id in [Self.sessionID, Self.tabID, Self.paneID] {
            #expect(!text.uppercased().contains(id))
        }
        #expect(!text.contains("Session: "))
    }

    @Test func initializeWithUnknownVersionAnswersWithLatestSupported() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
            let reply = try await harness.reply("initialize (unknown version)")
            #expect(reply["result"]?["protocolVersion"] == .string(MCPServer.supportedProtocolVersions[0]))
        }
    }

    @Test func toolsListWithEveryGroupMatchesCatalog() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), startupGroups: Set(MCPToolGroup.allCases)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#)
            let reply = try await harness.reply("tools/list")
            guard case let .array(tools)? = reply["result"]?["tools"] else {
                Issue.record("no tools array")
                return
            }
            let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn))
            #expect(tools.compactMap { $0["name"]?.stringValue } == catalog.tools.map(\.name))
            #expect(tools == catalog.tools.map(\.listEntry))
        }
    }

    @Test func toolsCallIdRunsTheVerbWithJSONAndReturnsItsStdout() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"id","arguments":{}}}"#)
            let reply = try await harness.reply("tools/call id")
            #expect(text(reply) == Self.ok.stdout)
            #expect(reply["result"]?["isError"] == .bool(false))
            #expect(runner.calls.withLock { $0 } == [["id", "--json"]])
        }
    }

    @Test func toolsCallCapabilitiesReturnsTheCapabilitiesJSON() async throws {
        let payload = CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn)
        let json = try String(decoding: JSONEncoder().encode(payload), as: UTF8.self)
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: 0, stdout: json, stderr: ""))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"capabilities"}}"#)
            let reply = try await harness.reply("tools/call capabilities")
            let returned = try #require(text(reply))
            #expect(try JSONDecoder().decode(CapabilitiesPayload.self, from: Data(returned.utf8)) == payload)
            #expect(runner.calls.withLock { $0 } == [["capabilities", "--json"]])
        }
    }

    @Test func nonZeroExitIsAToolErrorCarryingExitCodeMeaningAndStderr() async throws {
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: 1, stdout: "", stderr: "batty: no such pane\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pane_focus","arguments":{"id":"X"}}}"#)
            let reply = try await harness.reply("tools/call pane_focus")
            #expect(reply["result"]?["isError"] == .bool(true))
            let body = try #require(text(reply))
            #expect(body.hasPrefix("exit 1: CLI-side failure"))
            #expect(body.contains("batty: no such pane"))
        }
    }

    @Test func notStartedIsAToolErrorThatSaysNothingWasDone() async throws {
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: XPCExitCode.notStarted, stdout: "", stderr: "batty: \(UnansweredText.notStarted)\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pane_split","arguments":{}}}"#)
            let reply = try await harness.reply("tools/call pane_split")
            #expect(reply["result"]?["isError"] == .bool(true))
            let body = try #require(text(reply))
            #expect(body.hasPrefix("exit 13: "))
            #expect(body.contains("so nothing was done"))
        }
    }

    private func texts(_ reply: MCPJSONValue) -> [String] {
        guard case let .array(content)? = reply["result"]?["content"] else { return [] }
        return content.compactMap { $0["text"]?.stringValue }
    }

    @Test func commandFailedExitIsANormalResultCarryingTheReply() async throws {
        let stdout = #"{"created":true,"exitCode":2,"waitResult":"exited"}"# + "\n"
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: XPCExitCode.commandFailed, stdout: stdout, stderr: "batty: command exited 2\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pane_split","arguments":{"command":"./deploy.sh","wait":true}}}"#)
            let reply = try await harness.reply("tools/call pane_split")
            #expect(reply["result"]?["isError"] == .bool(false))
            let bodies = texts(reply)
            #expect(bodies.count == 1)
            let json = try JSONSerialization.jsonObject(with: Data((bodies.first ?? "").utf8)) as? [String: Any]
            #expect(json?["exitCode"] as? Int == 2)
            #expect(json?["waitResult"] as? String == "exited")
            #expect(json?["created"] as? Bool == true)
            #expect(json?["hint"] as? String == "command exited 2")
            #expect(!bodies.contains { $0.contains("exit 9:") })
        }
    }

    @Test func waitIncompleteExitIsANormalResult() async throws {
        let stdout = #"{"waitResult":"timedOut"}"# + "\n"
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: XPCExitCode.waitIncomplete, stdout: stdout, stderr: "batty: still running after 1 seconds\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pane_wait","arguments":{"pane":"X"}}}"#)
            let reply = try await harness.reply("tools/call pane_wait")
            #expect(reply["result"]?["isError"] == .bool(false))
            let bodies = texts(reply)
            #expect(bodies.count == 1)
            let json = try JSONSerialization.jsonObject(with: Data((bodies.first ?? "").utf8)) as? [String: Any]
            #expect(json?["waitResult"] as? String == "timedOut")
            #expect(json?["hint"] as? String == "still running after 1 seconds")
        }
    }

    @Test func waitingIsNotAnError() async throws {
        let stdout = #"{"exitCode":12,"status":"waiting"}"# + "\n"
        let runner = ScriptedRunner(result: MCPToolRunResult(
            exitCode: XPCExitCode.awaitingUser, stdout: stdout, stderr: "batty: Waiting for the user in Batty on MacBook. It isn't done yet.\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list","arguments":{}}}"#)
            let reply = try await harness.reply("tools/call list")
            #expect(reply["result"]?["isError"] == .bool(false))
            let fields = try Self.decodedObject(texts(reply).first)
            #expect(fields["status"] == .string("waiting"))
            #expect(fields["hint"] == .string("Waiting for the user in Batty on MacBook. It isn't done yet."))
        }
    }

    @Test func aPartialResultIsNotAToolError() async throws {
        let runner = ScriptedRunner(result: MCPToolRunResult(
            exitCode: XPCExitCode.partlyDone, stdout: #"{"changed":true}"# + "\n", stderr: "batty: t-2 isn't shown: that terminal has ended\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list","arguments":{}}}"#)
            let reply = try await harness.reply("tools/call list")
            #expect(reply["result"]?["isError"] == .bool(false))
            let fields = try Self.decodedObject(texts(reply).first)
            #expect(fields["changed"] == .bool(true))
            #expect(fields["hint"] == .string("t-2 isn't shown: that terminal has ended"))
        }
    }

    private static func decodedObject(_ text: String?) throws -> [String: MCPJSONValue] {
        let value = try JSONDecoder().decode(MCPJSONValue.self, from: Data((text ?? "").utf8))
        guard case let .object(fields) = value else { throw CocoaError(.coderReadCorrupt) }
        return fields
    }

    @Test func waitHintStripsTheBattyPrefixAndTrailingNewline() throws {
        let texts = MCPServer.waitResultTexts(stdout: #"{"waitResult":"tabClosed"}"#, stderr: "batty: the tab closed before the command exited\n")
        #expect(texts.count == 1)
        #expect(try Self.decodedObject(texts.first)["hint"] == .string("the tab closed before the command exited"))
    }

    @Test func waitHintJoinsSeveralStderrLines() throws {
        let texts = MCPServer.waitResultTexts(stdout: #"{"waitResult":"timedOut"}"#, stderr: "batty: still running after 5 seconds\nbatty: the server keeps running\n")
        #expect(try Self.decodedObject(texts.first)["hint"] == .string("still running after 5 seconds\nthe server keeps running"))
    }

    @Test func waitResultWithoutStderrIsStdoutVerbatim() {
        let stdout = "{ \"waitResult\" : \"exited\", \"exitCode\" : 1 }\n"
        #expect(MCPServer.waitResultTexts(stdout: stdout, stderr: "") == [stdout])
    }

    @Test func waitResultWithoutStdoutKeepsStderr() {
        #expect(MCPServer.waitResultTexts(stdout: "", stderr: "batty: command exited 2\n") == ["batty: command exited 2\n"])
    }

    @Test func waitResultWithNonJSONStdoutKeepsBothItems() {
        #expect(MCPServer.waitResultTexts(stdout: "not json", stderr: "batty: command exited 2\n") == ["not json", "batty: command exited 2\n"])
    }

    @Test func waitResultWithDeeplyNestedStdoutKeepsBothItems() {
        let stdout = #"{"a":"# + String(repeating: "[", count: 64) + String(repeating: "]", count: 64) + "}"
        #expect(MCPServer.waitResultTexts(stdout: stdout, stderr: "batty: command exited 2\n") == [stdout, "batty: command exited 2\n"])
    }

    @Test func waitResultKeepsAnExistingHintKey() {
        let stdout = #"{"hint":"original","waitResult":"exited"}"#
        #expect(MCPServer.waitResultTexts(stdout: stdout, stderr: "batty: command exited 2\n") == [stdout, "batty: command exited 2\n"])
    }

    @Test func waitResultPreservesNestedFieldsAndNumbers() throws {
        let stdout = #"{"exitCode":3,"server":{"name":"web","pid":4321,"url":"http://localhost:8080/app"},"waitResult":"exited"}"#
        let texts = MCPServer.waitResultTexts(stdout: stdout, stderr: "batty: command exited 3\n")
        #expect(texts.count == 1)
        var merged = try Self.decodedObject(texts.first)
        #expect(merged.removeValue(forKey: "hint") == .string("command exited 3"))
        #expect(merged == (try Self.decodedObject(stdout)))
        #expect(texts.first?.contains("http://localhost:8080/app") == true)
    }

    @Test func waitResultKeepsZeroAndOneAsNumbersAndBooleansAsBooleans() throws {
        let stdout = #"{"created":true,"exitCode":1,"name":"café ✓","retries":0,"unique":false,"waitResult":"exited"}"#
        let texts = MCPServer.waitResultTexts(stdout: stdout, stderr: "batty: command exited 1\n")
        #expect(texts.count == 1)
        let merged = try Self.decodedObject(texts.first)
        #expect(merged["exitCode"] == .int(1))
        #expect(merged["retries"] == .int(0))
        #expect(merged["created"] == .bool(true))
        #expect(merged["unique"] == .bool(false))
        #expect(merged["name"] == .string("café ✓"))
        #expect(texts.first?.contains(#""exitCode" : 1"#) == true)
        #expect(texts.first?.contains("café ✓") == true)
    }

    private func callText(_ result: MCPToolRunResult) async throws -> (isError: MCPJSONValue?, text: String?) {
        let runner = ScriptedRunner(result: result)
        var out: (MCPJSONValue?, String?) = (nil, nil)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pane_state","arguments":{"pane":"X"}}}"#)
            let reply = try await harness.reply("tools/call pane_state")
            out = (reply["result"]?["isError"], text(reply))
        }
        return out
    }

    @Test func requestFailedIsAToolErrorWithTheAppsMessageAlone() async throws {
        let (isError, body) = try await callText(MCPToolRunResult(exitCode: XPCExitCode.requestFailed, stdout: "", stderr: "batty: request failed — pane is not a terminal pane\n"))
        #expect(isError == .bool(true))
        #expect(body == "pane is not a terminal pane")
    }

    @Test func requestFailedKeepsStdoutAfterTheMessage() async throws {
        let (isError, body) = try await callText(MCPToolRunResult(exitCode: XPCExitCode.requestFailed, stdout: "{\"serverID\":\"A\"}\n", stderr: "batty: tailnet: e\n"))
        #expect(isError == .bool(true))
        #expect(body?.hasPrefix("tailnet: e") == true)
        #expect(body?.contains("{\"serverID\":\"A\"}") == true)
    }

    @Test func requestFailedWithoutStderrFallsBackToTheMeaning() async throws {
        let (isError, body) = try await callText(MCPToolRunResult(exitCode: XPCExitCode.requestFailed, stdout: "", stderr: ""))
        #expect(isError == .bool(true))
        #expect(body?.hasPrefix("exit 4: Delivered to the app") == true)
    }

    @Test func otherFailuresKeepTheExitCodeMeaning() async throws {
        let (isError, body) = try await callText(MCPToolRunResult(exitCode: XPCExitCode.appUnavailable, stdout: "", stderr: "batty: app is not running\n"))
        #expect(isError == .bool(true))
        #expect(body?.hasPrefix("exit 3: ") == true)
        #expect(body?.contains("batty: app is not running") == true)
    }

    @Test func refusalTextStripsOnlyTheLeadingPrefix() {
        #expect(MCPServer.refusalText(stderr: "batty: request failed — tab is running ./watch.sh; pass --force (MCP force: true) to end it and close\n", stdout: "")
            == "tab is running ./watch.sh; pass --force (MCP force: true) to end it and close")
        #expect(MCPServer.refusalText(stderr: "batty: request failed — see batty: help\n", stdout: "") == "see batty: help")
        #expect(MCPServer.refusalText(stderr: "\n", stdout: "x") == nil)
    }

    @Test func invalidArgumentsAreAToolErrorNotAProtocolError() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"id","arguments":{"bogus":1}}}"#)
            let reply = try await harness.reply("tools/call bogus arguments")
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(runner.calls.withLock { $0 }.isEmpty)
        }
    }

    @Test func unknownToolIsInvalidParams() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"mcp"}}"#)
            let reply = try await harness.reply("tools/call unknown tool")
            #expect(reply["error"]?["code"] == .int(-32602))
        }
    }

    @Test func unknownMethodIsMethodNotFound() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
            let reply = try await harness.reply("resources/list")
            #expect(reply["error"]?["code"] == .int(-32601))
            #expect(reply["id"] == .int(7))
        }
    }

    @Test func malformedLineIsParseErrorWithNullID() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send("{not json")
            let reply = try await harness.reply("malformed line")
            #expect(reply["error"]?["code"] == .int(-32700))
            #expect(reply["id"] == .null)
        }
    }

    /// A `notify` call of `levels` levels in all; the message, `params` and `arguments` are three.
    private static func nestedCall(_ levels: Int, objects: Bool = false, id: String = "1") -> String {
        let inner = levels - 3
        let value = objects
            ? String(repeating: #"{"":"#, count: inner) + "1" + String(repeating: "}", count: inner)
            : String(repeating: "[", count: inner) + String(repeating: "]", count: inner)
        return #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"notify","arguments":{"title":\#(value)}}}"#
    }

    @Test(arguments: [65, 400, 8_000], [false, true])
    func aDeeplyNestedLineIsRefusedAndTheServerGoesOn(_ levels: Int, objects: Bool) async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(Self.nestedCall(levels, objects: objects))
            let refusal = try await harness.reply("nested call")
            #expect(refusal["error"]?["code"] == .int(-32600))
            #expect(refusal["error"]?["message"] == .string("Message is nested too deeply"))
            harness.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
            let ping = try await harness.reply("ping (id 2)")
            #expect(ping["id"] == .int(2))
            #expect(ping["result"] == .object([:]))
        }
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    @Test func theRefusalCarriesTheRequestsID() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(Self.nestedCall(400, id: "41"))
            let number = try await harness.reply("nested call (id 41)")
            #expect(number["id"] == .int(41))
            harness.send(Self.nestedCall(400, id: #""call-7""#))
            let string = try await harness.reply("nested call (id call-7)")
            #expect(string["id"] == .string("call-7"))
        }
    }

    @Test func aDeepNotificationGetsNoReply() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            for levels in [100, 400] {
                let value = String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
                harness.send(#"{"jsonrpc":"2.0","method":"notifications/progress","params":\#(value)}"#)
            }
            harness.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
            let first = try await harness.reply("ping (id 2)")
            #expect(first["id"] == .int(2))
            #expect(first["result"] == .object([:]))
        }
    }

    @Test(arguments: ["null", "true", "[1]"])
    func aDeepMessageWithAnUnusableIDIsAnsweredWithANullID(_ id: String) async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(Self.nestedCall(100, id: id))
            let reply = try await harness.reply("nested call")
            #expect(reply["error"]?["code"] == .int(-32600))
            #expect(reply["id"] == .null)
        }
    }

    @Test func aDeepMessageThatIsNoRequestIsAnsweredWithANullID() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            let value = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
            for line in [value, #"{"jsonrpc":"2.0","params":\#(value)}"#] {
                harness.send(line)
                let reply = try await harness.reply("deep message without a method")
                #expect(reply["error"]?["code"] == .int(-32600))
                #expect(reply["id"] == .null)
            }
        }
    }

    @Test func theRefusalHasNoIDWhenItCannotBeRead() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(Self.nestedCall(8_000, id: "41"))
            let reply = try await harness.reply("nested call")
            #expect(reply["error"]?["code"] == .int(-32600))
            #expect(reply["id"] == .null)
        }
    }

    @Test func aMessageAtTheNestingLimitIsRead() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            // The message itself is one level.
            let params = String(repeating: "[", count: 63) + String(repeating: "]", count: 63)
            harness.send(#"{"jsonrpc":"2.0","id":3,"method":"ping","params":\#(params)}"#)
            let reply = try await harness.reply("ping (id 3)")
            #expect(reply["id"] == .int(3))
            #expect(reply["result"] == .object([:]))
        }
    }

    @Test func aLineInUTF16IsAParseError() async throws {
        let ping = try #require(#"{"jsonrpc":"2.0","id":4,"method":"ping"}"#.data(using: .utf16LittleEndian))
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.sendRaw(ping + [0x0A])
            let reply = try await harness.reply("UTF-16 ping")
            #expect(reply["error"]?["code"] == .int(-32700))
            #expect(reply["id"] == .null)
        }
    }

    @Test func notificationsGetNoReply() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            harness.send(#"{"jsonrpc":"2.0","method":"some/unknown"}"#)
            harness.send(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
            let reply = try await harness.reply("ping (id 8)")
            #expect(reply["id"] == .int(8))
        }
    }

    @Test func replyAfterTheClientClosedOutputDoesNotKillTheRunner() async throws {
        let harness = MCPHarness(runner: ScriptedRunner(result: Self.ok))
        try harness.output.fileHandleForReading.close()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        try harness.input.fileHandleForWriting.close()
        let serving = harness.serving
        let returned = await awaitBounded { await serving.value }
        #expect(returned, "serve did not return after its reply hit a closed pipe")
        if !returned { serving.cancel() }
    }

    @Test func pingAnswersEmptyResult() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#)
            let reply = try await harness.reply("ping (id 9)")
            #expect(reply["result"] == .object([:]))
        }
    }

    @Test func aNULInAnArgumentIsRefusedAndTheServerGoesOn() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"notify","arguments":{"title":"a\u0000b"}}}"#)
            let refusal = try await harness.reply("notify")
            #expect(refusal["result"]?["isError"] == .bool(true))
            #expect(text(refusal) == #"invalid arguments: argument "title" must not contain a NUL character (U+0000)"#)
            harness.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
            let pong = try await harness.reply("ping")
            #expect(pong["id"] == .int(2))
            #expect(pong["result"] != nil)
        }
        #expect(runner.calls.withLock { $0 }.isEmpty)
    }

    /// The reply to one call of `tool` whose `batty` is a script with `body`.
    private func reply(tool: String, arguments: String = "{}", body: String) async throws -> MCPJSONValue {
        let dir = FileManager.default.temporaryDirectory.appending(path: "batty-1128-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appending(path: "batty")
        try "#!/bin/sh\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return try await MCPHarness.withHarness(runner: SubprocessToolRunner(executableURL: script)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"#)
            return try await harness.reply(tool)
        }
    }

    @Test(arguments: [9, 10, 11, 4, 12])
    func aToolCallWhoseProcessWasKilledIsAnError(_ signal: Int) async throws {
        let result = try await reply(tool: "notify", arguments: #"{"title":"hi"}"#, body: "echo partial; echo why >&2; kill -\(signal) $$")
        #expect(result["result"]?["isError"] == .bool(true))
        #expect(text(result) ==
            "The batty command was stopped by signal \(signal) before it finished. It may have been done: check there before trying again.\nwhy\n\npartial\n")
    }

    @Test func aKilledReadOnlyCallDoesNotSayItMayHaveBeenDone() async throws {
        let result = try await reply(tool: "list", body: "kill -9 $$")
        #expect(result["result"]?["isError"] == .bool(true))
        #expect(text(result) == "The batty command was stopped by signal 9 before it finished.")
    }

    @Test func aCommandThatExitsNineIsStillANormalResult() async throws {
        let result = try await reply(tool: "notify", arguments: #"{"title":"hi"}"#, body: "echo reply; exit 9")
        #expect(result["result"]?["isError"] == .bool(false))
        #expect(text(result) == "reply\n")
    }

    @Test func aNULNeverReachesTheProcess() async {
        let result = await SubprocessToolRunner(executableURL: URL(filePath: "/bin/echo")).run(["-n", "--command=make test\u{0} && make deploy"])
        #expect(result.exitCode == 1)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.contains("NUL"))
    }

    @Test func cancelledNotificationCancelsTheInFlightCall() async throws {
        let runner = SuspendingRunner()
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"id"}}"#)
            try await harness.awaitSignal(runner.started, "runner started")
            harness.send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":10}}"#)
            try await harness.awaitSignal(runner.cancelled, "runner saw cancellation")
            harness.send(#"{"jsonrpc":"2.0","id":11,"method":"ping"}"#)
            let reply = try await harness.reply("ping after cancel (id 11)")
            #expect(reply["id"] == .int(11))
        }
    }

    @Test(arguments: ["\u{2028}", "\u{2029}", "\u{0085}"])
    func rawLineSeparatorInsideAStringIsOneMessage(separator: String) async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":7,"method":"ping","params":{"x":"a"# + separator + #"b"}}"#)
            harness.send(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
            let first = try await harness.reply("ping with separator (id 7)")
            #expect(first["id"] == .int(7))
            #expect(first["result"] == .object([:]))
            #expect(first["error"] == nil)
            let second = try await harness.reply("ping (id 8)")
            #expect(second["id"] == .int(8))
        }
    }

    @Test func loneCarriageReturnMidLineIsNotAMessageBoundary() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send("{\"jsonrpc\":\"2.0\",\r\"id\":7,\"method\":\"ping\"}")
            harness.send(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
            let first = try await harness.reply("ping with lone CR (id 7)")
            #expect(first["id"] == .int(7))
            #expect(first["error"] == nil)
            let second = try await harness.reply("ping (id 8)")
            #expect(second["id"] == .int(8))
        }
    }

    @Test func crlfTerminatedLineIsParsed() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.sendRaw(Data(#"{"jsonrpc":"2.0","id":12,"method":"ping"}"#.utf8 + [0x0D, 0x0A]))
            harness.send(#"{"jsonrpc":"2.0","id":14,"method":"ping"}"#)
            let first = try await harness.reply("CRLF ping (id 12)")
            #expect(first["id"] == .int(12))
            #expect(first["result"] == .object([:]))
            let second = try await harness.reply("ping (id 14)")
            #expect(second["id"] == .int(14))
        }
    }

    @Test func finalLineWithoutNewlineIsProcessedAtEndOfFile() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.sendRaw(Data(#"{"jsonrpc":"2.0","id":13,"method":"ping"}"#.utf8))
            await harness.close()
            let reply = try await harness.reply("unterminated ping (id 13)")
            #expect(reply["id"] == .int(13))
        }
    }

    @Test func serveReturnsWhenInputCloses() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            await harness.close()
            #expect(harness.serving.isCancelled == false)
        }
    }

    @Test func idleInputOnOneServerDoesNotStallAnother() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { idle in
            idle.send(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
            let first = try await idle.reply("ping on A")
            #expect(first["id"] == .int(1))
            try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { other in
                other.send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
                let second = try await other.reply("ping on B while A idles")
                #expect(second["id"] == .int(2))
            }
        }
    }
}

nonisolated struct MCPLineFramerTests {
    private func frame(_ bytes: [UInt8]) -> (lines: [Data], rest: Data?) {
        var framer = MCPLineFramer()
        let lines = bytes.compactMap { framer.append($0) }
        return (lines, framer.finish())
    }

    @Test func splitsOnlyOnLineFeed() {
        let result = frame(Array("a\u{2028}b\nc\u{2029}d\u{0085}e\n".utf8))
        #expect(result.lines == [Data("a\u{2028}b".utf8), Data("c\u{2029}d\u{0085}e".utf8)])
        #expect(result.rest == nil)
    }

    @Test func dropsOneTrailingCarriageReturn() {
        #expect(frame(Array("x\r\r\n".utf8)).lines == [Data("x\r".utf8)])
        #expect(frame(Array("a\rb\n".utf8)).lines == [Data("a\rb".utf8)])
    }

    @Test func finishReturnsUnterminatedRemainderOrNil() {
        #expect(frame(Array("ab".utf8)).rest == Data("ab".utf8))
        #expect(frame(Array("ab\n".utf8)).rest == nil)
    }
}

nonisolated extension MCPServerTests {
    private static let coreCatalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolCatalogTests.flagOn))

    private func json(_ reply: MCPJSONValue) throws -> MCPJSONValue {
        let body = try #require(text(reply))
        return try JSONDecoder().decode(MCPJSONValue.self, from: Data(body.utf8))
    }

    private func names(_ value: MCPJSONValue?) -> [String] {
        guard case let .array(items)? = value else { return [] }
        return items.compactMap { $0["name"]?.stringValue ?? $0.stringValue }
    }

    private func callBattyTools(_ harness: MCPHarness, id: Int, _ arguments: String) {
        harness.send(#"{"jsonrpc":"2.0","id":"# + "\(id)" + #","method":"tools/call","params":{"name":"batty_tools","arguments":"# + arguments + "}}")
    }

    @Test func toolsListByDefaultIsCorePlusBattyTools() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            let listed = names(try await harness.reply("tools/list")["result"]?["tools"])
            let expected = MCPToolListing(catalog: Self.coreCatalog, loaded: []).listEntries.compactMap { $0["name"]?.stringValue }
            #expect(listed == expected)
            #expect(listed.last == "batty_tools")
            #expect(!listed.contains("server_start"))
        }
    }

    static let claudeCodeInitialize = #"{"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{"roots":{"listChanged":true},"elicitation":{"form":{},"url":{}}},"clientInfo":{"name":"claude-code","title":"Claude Code","version":"2.1.332","description":"Anthropic's agentic coding tool","websiteUrl":"https://claude.com/claude-code"}},"jsonrpc":"2.0","id":0}"#

    @Test func claudeCodeInitializeListsEveryToolWithoutBattyTools() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(Self.claudeCodeInitialize)
            let initialize = try await harness.reply("initialize")
            #expect(initialize["id"] == .int(0))
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            let reply = try await harness.reply("tools/list")
            #expect(reply["id"] == .int(1))
            guard case let .array(tools)? = reply["result"]?["tools"] else {
                Issue.record("no tools array")
                return
            }
            #expect(tools == Self.coreCatalog.tools.map(\.listEntry))
            #expect(!names(.array(tools)).contains("batty_tools"))
        }
    }

    @Test func claudeCodeInstructionsCarryEveryGroupsHintsAndNoGroupsLine() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: Self.inBatty) { harness in
            harness.send(Self.claudeCodeInitialize)
            let instructions = try #require(try await harness.reply("initialize")["result"]?["instructions"]?.stringValue)
            #expect(instructions.contains("`server_start`"))
            #expect(instructions.contains("`session_remind`"))
            #expect(instructions.contains("Static sites:"))
            #expect(!instructions.contains("batty_tools"))
            #expect(instructions.count < 1800)
        }
    }

    @Test(arguments: [
        #"{"protocolVersion":"2025-11-25","clientInfo":{"name":"t","version":"1"}}"#,
        #"{"protocolVersion":"2025-11-25","clientInfo":{"name":"codex-mcp-client","version":"0.1"}}"#,
        #"{"protocolVersion":"2025-11-25"}"#,
        #"{"protocolVersion":"2025-11-25","clientInfo":"claude-code"}"#,
    ])
    func otherClientsKeepTheCoreList(params: String) async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":"# + params + "}")
            let instructions = try #require(try await harness.reply("initialize")["result"]?["instructions"]?.stringValue)
            #expect(instructions.contains("`batty_tools`"))
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            let listed = names(try await harness.reply("tools/list")["result"]?["tools"])
            #expect(listed == MCPToolListing(catalog: Self.coreCatalog, loaded: []).listEntries.compactMap { $0["name"]?.stringValue })
            #expect(listed.last == "batty_tools")
        }
    }

    @Test func allToolsStartupStaysFullForOtherClients() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), startupGroups: Set(MCPToolGroup.allCases)) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"t"}}}"#)
            _ = try await harness.reply("initialize")
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            guard case let .array(tools)? = try await harness.reply("tools/list")["result"]?["tools"] else {
                Issue.record("no tools array")
                return
            }
            #expect(tools == Self.coreCatalog.tools.map(\.listEntry))
        }
    }

    @Test func claudeCodeInitializeKeepsTheFullListWithAllToolsOn() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), startupGroups: Set(MCPToolGroup.allCases)) { harness in
            harness.send(Self.claudeCodeInitialize)
            _ = try await harness.reply("initialize")
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            guard case let .array(tools)? = try await harness.reply("tools/list")["result"]?["tools"] else {
                Issue.record("no tools array")
                return
            }
            #expect(tools == Self.coreCatalog.tools.map(\.listEntry))
        }
    }

    @Test func enableReplyTellsOnDemandHostsToSelectTheNewTools() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["servers"]}"#)
            _ = try await harness.reply("list_changed")
            let fallback = try #require(try json(try await harness.reply("enable servers"))["callFallback"]?.stringValue)
            #expect(fallback.contains("search for or select"))
            #expect(fallback.contains("call and arguments"))
        }
    }

    private func enableProjectsHints(environment: [String: String]) async throws -> [String] {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: environment) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["projects"]}"#)
            _ = try await harness.reply("list_changed")
            let body = try json(try await harness.reply("enable projects"))
            guard case let .array(hints)? = body["hints"] else {
                Issue.record("no hints array")
                return []
            }
            return hints.compactMap(\.stringValue)
        }
    }

    @Test func enableProjectsInARemoteTerminalIsRefused() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: AgentContextNoteRemoteRefusalTests.belfry) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["projects"]}"#)
            let reply = try await harness.reply("enable projects")
            #expect(reply["id"] == .int(1))
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(text(reply) == "invalid arguments: argument \"enable\" must be one of: servers")
        }
    }

    @Test func toolsListInARemoteTerminal() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: AgentContextNoteRemoteRefusalTests.belfry) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            let listed = names(try await harness.reply("tools/list")["result"]?["tools"])
            #expect(Set(listed) == ["capabilities", "ping", "status", "notify", "batty_tools"])
            callBattyTools(harness, id: 2, "{}")
            guard case let .array(groups)? = try json(try await harness.reply("batty_tools"))["groups"] else {
                Issue.record("no groups")
                return
            }
            #expect(groups.compactMap { $0["name"]?.stringValue } == ["servers"])
            callBattyTools(harness, id: 3, #"{"enable":["servers"]}"#)
            _ = try await harness.reply("list_changed")
            let body = try json(try await harness.reply("enable servers"))
            #expect(Set(names(body["tools"])) == Set(MCPToolGroup.membership[.servers] ?? []))
            #expect(body["hints"] == .array([]))
        }
    }

    @Test func theServersGroupLoadsInARemoteTerminalWithAChannel() async throws {
        let environment = AgentContextNoteRemoteRefusalTests.belfry.merging(["BELFRY_SOCKET": "/nowhere/s", "BELFRY_STATUS_SECRET": "s3cret"]) { $1 }
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok), environment: environment) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["servers"]}"#)
            _ = try await harness.reply("list_changed")
            let body = try json(try await harness.reply("enable servers"))
            #expect(Set(names(body["tools"])) == Set(MCPToolGroup.membership[.servers] ?? []))
            guard case let .array(hints)? = body["hints"] else { throw CancellationError() }
            #expect(hints.first?.stringValue?.contains("`open` shows the user the page") == true)
        }
    }

    @Test func anUnlistedToolStillRunsAndReturnsItsRefusal() async throws {
        let refusal = try #require(RemoteVerbTable.refusalMessage(path: "list", context: RemoteVerbTableTests.context))
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: 1, stdout: "", stderr: refusal + "\n"))
        try await MCPHarness.withHarness(runner: runner, environment: AgentContextNoteRemoteRefusalTests.belfry) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list","arguments":{}}}"#)
            let direct = try await harness.reply("tools/call list")
            callBattyTools(harness, id: 2, #"{"call":"list"}"#)
            let routed = try await harness.reply("batty_tools call list")
            for reply in [direct, routed] {
                #expect(reply["result"]?["isError"] == .bool(true))
                #expect(text(reply)?.contains(refusal) == true)
                #expect(text(reply)?.contains("a verb refused in a remote terminal") == true)
            }
            #expect(runner.calls.withLock { $0 }.count == 2)
        }
    }

    @Test(arguments: [[:], inBatty, inBatty.merging(AgentContextNoteRemoteRefusalTests.belfry) { $1 }])
    func enableProjectsOutsideARemoteTerminalKeepsTheHint(environment: [String: String]) async throws {
        let hints = try await enableProjectsHints(environment: environment)
        #expect(hints.contains { $0.contains("from-session") && $0.contains("background_list") })
    }

    @Test func enablingAGroupNotifiesThenListsItsTools() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["servers"]}"#)
            let notification = try await harness.reply("list_changed")
            #expect(notification["method"] == .string("notifications/tools/list_changed"))
            #expect(notification["id"] == nil)
            let reply = try await harness.reply("enable servers")
            #expect(reply["id"] == .int(1))
            #expect(reply["result"]?["isError"] == .bool(false))
            let body = try json(reply)
            #expect(Set(names(body["tools"])) == Set(MCPToolGroup.membership[.servers] ?? []))
            guard case let .array(hints)? = body["hints"] else {
                Issue.record("no hints")
                return
            }
            #expect(hints.contains { $0.stringValue?.contains("`server_serve`") == true })
            harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
            let listed = Set(names(try await harness.reply("tools/list")["result"]?["tools"]))
            #expect(listed.isSuperset(of: MCPToolGroup.membership[.servers] ?? []))
            #expect(!listed.contains("project_create"))
        }
    }

    @Test func enablingALoadedGroupSendsNoNotification() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["bells"]}"#)
            _ = try await harness.reply("list_changed")
            _ = try await harness.reply("first enable")
            callBattyTools(harness, id: 2, #"{"enable":["bells"]}"#)
            harness.send(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
            let second = try await harness.reply("second enable")
            #expect(second["id"] == .int(2))
            #expect(Set(names(try json(second)["tools"])) == Set(MCPToolGroup.membership[.bells] ?? []))
            let ping = try await harness.reply("ping")
            #expect(ping["id"] == .int(3))
        }
    }

    @Test func enablingAnUnknownGroupIsAToolError() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["status"]}"#)
            let reply = try await harness.reply("enable status")
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(text(reply)?.contains("servers, projects, bells") == true)
        }
    }

    @Test func battyToolsWithoutArgumentsListsTheGroups() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, "{}")
            let body = try json(try await harness.reply("batty_tools"))
            guard case let .array(groups)? = body["groups"] else {
                Issue.record("no groups")
                return
            }
            #expect(groups.compactMap { $0["name"]?.stringValue } == ["servers", "projects", "bells"])
            #expect(groups.allSatisfy { $0["loaded"] == .bool(false) })
        }
    }

    @Test func battyToolsCallRunsTheToolLikeToolsCall() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"server_list","arguments":{"name":"api"}}}"#)
            let direct = try await harness.reply("tools/call server_list")
            callBattyTools(harness, id: 2, #"{"call":"server_list","arguments":{"name":"api"}}"#)
            let routed = try await harness.reply("batty_tools call server_list")
            #expect(direct["result"] == routed["result"])
            let calls = runner.calls.withLock { $0 }
            #expect(calls.count == 2)
            #expect(calls.first == calls.last)
        }
    }

    @Test func battyToolsCallValidatesArgumentsAgainstTheTool() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            callBattyTools(harness, id: 1, #"{"call":"server_list","arguments":{"bogus":1}}"#)
            let reply = try await harness.reply("bad arguments")
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(text(reply)?.hasPrefix("invalid arguments: unknown argument") == true)
            #expect(runner.calls.withLock { $0 }.isEmpty)
        }
    }

    @Test func battyToolsRejectsEnableWithCall() async throws {
        try await MCPHarness.withHarness(runner: ScriptedRunner(result: Self.ok)) { harness in
            callBattyTools(harness, id: 1, #"{"enable":["servers"],"call":"server_list"}"#)
            let reply = try await harness.reply("enable+call")
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(text(reply)?.contains("not both") == true)
        }
    }

    @Test(arguments: ["batty_tools", "no_such_tool"])
    func battyToolsCallRejectsItselfAndUnknownNames(name: String) async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            callBattyTools(harness, id: 1, #"{"call":""# + name + #""}"#)
            let reply = try await harness.reply("call \(name)")
            #expect(reply["result"]?["isError"] == .bool(true))
            #expect(text(reply)?.contains("batty_tools with no arguments") == true)
            #expect(runner.calls.withLock { $0 }.isEmpty)
        }
    }

    @Test func toolsCallRunsAToolOutsideTheLoadedGroups() async throws {
        let runner = ScriptedRunner(result: Self.ok)
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"server_stop","arguments":{"port":8080}}}"#)
            let reply = try await harness.reply("server_stop")
            #expect(reply["result"]?["isError"] == .bool(false))
            let calls = runner.calls.withLock { $0 }
            #expect(calls.count == 1)
            #expect(calls.first?.contains("stop") == true, "\(calls)")
        }
    }
}

nonisolated struct MCPServerSuccessTextsTests {
    static let warning = AgentContextNote.remoteCommandWarning(context: BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron"))

    @Test func successTextsWithoutTheRemoteWarningIsStdoutAlone() {
        #expect(MCPServer.successTexts(stdout: "{\"pid\":1}\n", stderr: "batty: warning: catalog is stale\n") == ["{\"pid\":1}\n"])
        #expect(MCPServer.successTexts(stdout: "", stderr: "") == [""])
    }

    @Test func successTextsAddsTheRemoteWarning() throws {
        let texts = MCPServer.successTexts(stdout: "{\"pid\":1}\n", stderr: Self.warning + "\n")
        #expect(texts.count == 2)
        #expect(texts.first == "{\"pid\":1}\n")
        let second = try #require(texts.last)
        #expect(!second.hasPrefix("batty: "))
        #expect(second.contains("cameron"))
    }

    @Test func successTextsWithOnlyTheWarning() {
        #expect(MCPServer.successTexts(stdout: "", stderr: Self.warning + "\n") == [String(Self.warning.dropFirst("batty: ".count))])
    }

    @Test func successfulCallInARemoteTerminalCarriesTheWarning() async throws {
        let runner = ScriptedRunner(result: MCPToolRunResult(exitCode: 0, stdout: "{\"pid\":1}\n", stderr: Self.warning + "\n"))
        try await MCPHarness.withHarness(runner: runner) { harness in
            harness.send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"status","arguments":{}}}"#)
            let reply = try await harness.reply("tools/call status")
            #expect(reply["result"]?["isError"] == .bool(false))
            guard case let .array(content)? = reply["result"]?["content"] else {
                Issue.record("no content")
                return
            }
            let texts = content.compactMap { $0["text"]?.stringValue }
            #expect(texts == ["{\"pid\":1}\n", String(Self.warning.dropFirst("batty: ".count))])
        }
    }
}
