// MCPServer.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "MCPServer")

nonisolated enum MCPJSONValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MCPJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: MCPJSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    subscript(key: String) -> MCPJSONValue? {
        if case let .object(fields) = self { return fields[key] }
        return nil
    }

    var stringValue: String? {
        if case let .string(text) = self { return text }
        return nil
    }
}

nonisolated enum MCPErrorCode {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
}

/// What a refusal needs from a message too deep for `MCPJSONValue`, whose decoding recurses.
private nonisolated struct MCPDeepMessage: Decodable {
    /// `.null` when it is neither a number nor a string.
    let id: MCPJSONValue
    /// It has a method and no `id`, so JSON-RPC forbids an answer.
    let isNotification: Bool

    private enum CodingKeys: String, CodingKey { case id, method }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let number = try? container.decode(Int.self, forKey: .id) {
            id = .int(number)
        } else if let number = try? container.decode(Double.self, forKey: .id) {
            id = .double(number)
        } else if let text = try? container.decode(String.self, forKey: .id) {
            id = .string(text)
        } else {
            id = .null
        }
        isNotification = !container.contains(.id) && (try? container.decode(String.self, forKey: .method)) != nil
    }
}

/// A stdio MCP server: newline-delimited JSON-RPC 2.0, one message per line.
/// Nothing but protocol messages is ever written to `output`.
actor MCPServer {
    static let supportedProtocolVersions = ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26"]

    private var catalog: MCPToolCatalog
    private let runner: MCPToolRunner
    private let serverName: String
    private let serverVersion: String
    private let remoteTerminal: Bool
    private let hasChannel: Bool
    private let updates: MCPUpdates
    private let instructions: @Sendable (MCPToolListing, RemoteClientTools?) -> String
    private var inFlight: [MCPJSONValue: Task<Void, Never>] = [:]
    private var loadedGroups: Set<MCPToolGroup>

    /// What the Batty showing the terminal said at the start.
    private var client: RemoteClientTools?
    /// Until that Batty has answered or `initialize` has waited long enough.
    private var asking: Task<Void, Never>?
    /// The last `initialize` or `tools/list` that had to wait. Those after it wait too, to keep the order.
    private var lastWaiting: (id: Int, task: Task<Void, Never>)?
    private var waitingCount = 0
    private var hasInitialized = false
    private var inputHasEnded = false
    private var hasEnded = false

    /// The file that `catalog` was made from.
    private var identity: ExecutableIdentity?
    private var reloading: Task<Void, Never>?
    /// A file whose `capabilities` can't be read is tried again a few times, not before every call for days.
    private var unreadable: (identity: ExecutableIdentity, tries: Int)?
    static let reloadTries = 3
    /// Goes out with the next tool's reply, once.
    private var notice: String?

    init(catalog: MCPToolCatalog, runner: MCPToolRunner, serverName: String, serverVersion: String, startupGroups: Set<MCPToolGroup>, remoteTerminal: Bool, hasChannel: Bool = false, updates: MCPUpdates, instructions: @escaping @Sendable (MCPToolListing, RemoteClientTools?) -> String) {
        self.catalog = catalog
        self.loadedGroups = startupGroups
        self.remoteTerminal = remoteTerminal
        self.hasChannel = hasChannel
        self.updates = updates
        self.instructions = instructions
        self.runner = runner
        self.serverName = serverName
        self.serverVersion = serverVersion
    }

    /// Returns when `input` reaches end of file, after cancelling and
    /// awaiting any calls still running.
    func serve(input: FileHandle, output: FileHandle) async {
        await serve(chunks: MCPInput.chunks(from: input), output: output)
    }

    /// Returns when `chunks` ends, after cancelling and awaiting any calls
    /// still running.
    func serve<Input: AsyncSequence>(chunks: Input, output: FileHandle) async where Input.Element == Data {
        identity = updates.identity()
        askClient(output: output)
        do {
            var framer = MCPLineFramer()
            for try await chunk in chunks {
                for byte in chunk {
                    if let line = framer.append(byte) {
                        handle(line: line, output: output)
                    }
                }
            }
            if let last = framer.finish() {
                handle(line: last, output: output)
            }
        } catch {
            logger.error("mcp input failed: \(String(describing: error), privacy: .public)")
        }
        inputHasEnded = true
        reloading?.cancel()
        let remaining = Array(inFlight.values)
        for task in remaining { task.cancel() }
        for task in remaining { await task.value }
        // A client that closes its end after its last request still gets the answer.
        await lastWaiting?.task.value
        hasEnded = true
    }

    private func handle(line: Data, output: FileHandle) {
        guard line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) else { return }
        // JSONDecoder also reads UTF-16, which the nesting scan can't. UTF-8 JSON has no zero byte.
        guard !line.contains(0) else {
            send(error: MCPErrorCode.parseError, message: "Parse error", id: .null, output: output)
            return
        }
        guard !JSONNesting.exceeds(JSONNesting.agentLimit, in: line) else {
            // Nil when it isn't an object, or is too deep for Foundation's parser too.
            let message = try? JSONDecoder().decode(MCPDeepMessage.self, from: line)
            if message?.isNotification == true {
                logger.error("mcp notification ignored: nested too deeply")
                return
            }
            send(error: MCPErrorCode.invalidRequest, message: "Message is nested too deeply", id: message?.id ?? .null, output: output)
            return
        }
        guard let message = try? JSONDecoder().decode(MCPJSONValue.self, from: line) else {
            send(error: MCPErrorCode.parseError, message: "Parse error", id: .null, output: output)
            return
        }
        guard case .object = message, let method = message["method"]?.stringValue else {
            send(error: MCPErrorCode.invalidRequest, message: "Invalid Request", id: message["id"] ?? .null, output: output)
            return
        }
        let params = message["params"]
        guard let id = message["id"] else {
            handleNotification(method: method, params: params)
            return
        }
        switch method {
        case "initialize":
            whenSettled {
                self.send(result: self.initializeResult(params: params), id: id, output: output)
                self.hasInitialized = true
            }
        case "ping":
            send(result: .object([:]), id: id, output: output)
        case "tools/list":
            whenSettled(reloadingTo: output) {
                self.send(result: .object(["tools": .array(self.listing.listEntries)]), id: id, output: output)
            }
        case "tools/call":
            guard isUpdated else {
                startCall(params: params, id: id, output: output)
                return
            }
            inFlight[id] = Task {
                await self.reloadIfUpdated(output: output)
                self.inFlight[id] = nil
                guard !Task.isCancelled else { return }
                self.startCall(params: params, id: id, output: output)
            }
        default:
            send(error: MCPErrorCode.methodNotFound, message: "Method not found: \(method)", id: id, output: output)
        }
    }

    private func handleNotification(method: String, params: MCPJSONValue?) {
        guard method == "notifications/cancelled", let requestID = params?["requestId"] else { return }
        inFlight[requestID]?.cancel()
    }

    private func initializeResult(params: MCPJSONValue?) -> MCPJSONValue {
        let clientName = params?["clientInfo"]?["name"]?.stringValue
        let clientGroups = MCPToolGroup.clientGroups(clientName: clientName)
        loadedGroups.formUnion(clientGroups)
        logger.info("mcp initialize from \(clientName ?? "unknown", privacy: .public), every group: \(!clientGroups.isEmpty, privacy: .public)")
        let requested = params?["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil } ?? Self.supportedProtocolVersions[0]
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
            "serverInfo": .object(["name": .string(serverName), "version": .string(serverVersion)]),
            "instructions": .string(instructions(listing, client)),
        ])
    }

    // MARK: - Following what works

    private func askClient(output: FileHandle) {
        guard let ask = updates.askClient else { return }
        let (settled, continuation) = AsyncStream<Void>.makeStream()
        Task {
            if let client = await ask() { self.follow(client, output: output) }
            continuation.finish()
        }
        let limit = updates.limit
        let waiting = Task {
            await limit()
            continuation.finish()
        }
        asking = Task {
            for await _ in settled {}
            waiting.cancel()
            self.asking = nil
        }
    }

    /// Runs `reply` at once unless the tool list isn't known yet.
    private func whenSettled(reloadingTo output: FileHandle? = nil, _ reply: @escaping () -> Void) {
        guard asking != nil || lastWaiting != nil || (output != nil && isUpdated) else { return reply() }
        waitingCount += 1
        let id = waitingCount
        let (asking, earlier) = (asking, lastWaiting?.task)
        lastWaiting = (id, Task {
            await earlier?.value
            await asking?.value
            if let output { await self.reloadIfUpdated(output: output) }
            reply()
            if self.lastWaiting?.id == id { self.lastWaiting = nil }
        })
    }

    /// Takes over what the user's Batty said it can do. Without an answer the list stays.
    private func follow(_ client: RemoteClientTools, output: FileHandle) {
        if !hasInitialized { self.client = client }
        guard client.takes != .unknown else { return }
        place(output: output) { [hasChannel] in client.place(of: $0, channelIsBuilt: hasChannel) }
    }

    private func place(output: FileHandle, _ place: (CapabilitiesVerbPayload) -> RemoteTerminalPlace) {
        let payload = catalog.payload.placing(place)
        guard payload != catalog.payload else { return }
        catalog = MCPToolCatalog(payload: payload)
        logger.notice("mcp tool list changed with the user's Batty")
        if hasInitialized { sendListChanged(output: output) }
    }

    /// `status` and `capabilities` say what the user's Batty can do now, so their replies also
    /// correct the list. With `on` host they say nothing about it.
    private func learn(from result: MCPToolRunResult, toolName: String, output: FileHandle) {
        guard remoteTerminal, hasChannel else { return }
        let reply = Data(result.stdout.utf8)
        switch toolName {
        case "status":
            guard let status = try? JSONDecoder().decode(StatusJSONPayload.self, from: reply), let client = status.client else { return }
            follow(RemoteClientTools(client: client, message: status.message), output: output)
        case "capabilities":
            guard let payload = try? JSONDecoder().decode(CapabilitiesPayload.self, from: reply), let client = payload.client,
                  RemoteClientTools(client: client).takes != .unknown else { return }
            let places = Dictionary(payload.verbs.map { ($0.name, $0.remoteTerminal) }) { first, _ in first }
            place(output: output) { places[$0.name] ?? $0.remoteTerminal }
        default: return
        }
    }

    private var isUpdated: Bool {
        guard reloading == nil else { return true }
        guard let now = updates.identity(), now != identity else { return false }
        return unreadable?.identity != now || unreadable?.tries ?? 0 < Self.reloadTries
    }

    /// Every call that finds the file replaced waits for the same reload.
    private func reloadIfUpdated(output: FileHandle) async {
        if reloading == nil {
            // Nobody would end a reload that starts now.
            guard !inputHasEnded, isUpdated, let now = updates.identity() else { return }
            reloading = Task { await self.reload(from: now, output: output) }
        }
        await reloading?.value
    }

    /// The new file describes itself. While an update is still being copied it can't, or has changed
    /// again by now: then the old list stays and the next call tries again.
    private func reload(from now: ExecutableIdentity, output: FileHandle) async {
        let (runner, limit) = (runner, updates.reloadLimit)
        let description = Task { await runner.run(["capabilities", "--json"]) }
        let giveUp = Task {
            await limit()
            description.cancel()
        }
        let result = await withTaskCancellationHandler { await description.value } onCancel: { description.cancel() }
        giveUp.cancel()
        reloading = nil
        guard result.exitCode == 0, updates.identity() == now,
              let payload = try? JSONDecoder().decode(CapabilitiesPayload.self, from: Data(result.stdout.utf8))
        else {
            let tries = unreadable?.identity == now ? unreadable?.tries ?? 0 : 0
            unreadable = (now, tries + 1)
            logger.error("mcp: the replaced batty can't be read yet, exit \(result.exitCode, privacy: .public)")
            return
        }
        identity = now
        unreadable = nil
        catalog = MCPToolCatalog(payload: payload)
        notice = "Batty was updated to \(payload.cliVersion); the tool list was reloaded."
        logger.notice("mcp tool list reloaded from \(payload.cliVersion, privacy: .public)")
        sendListChanged(output: output)
    }

    private func sendListChanged(output: FileHandle) {
        write(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed")]), output: output)
    }

    private var listing: MCPToolListing { listing(loaded: loadedGroups) }

    private func listing(loaded: Set<MCPToolGroup>) -> MCPToolListing {
        MCPToolListing(catalog: catalog, loaded: loaded, remoteTerminal: remoteTerminal, channelIsBuilt: hasChannel)
    }

    /// Any catalog tool runs, listed or not: a host that validates names
    /// client-side reaches unlisted ones through `batty_tools` `call`.
    private func startCall(params: MCPJSONValue?, id: MCPJSONValue, output: FileHandle) {
        let name = params?["name"]?.stringValue
        if name == MCPToolGroup.metaToolName {
            handleBattyTools(arguments: params?["arguments"], id: id, output: output)
            return
        }
        guard let name, catalog.tool(named: name) != nil else {
            send(error: MCPErrorCode.invalidParams, message: "Unknown tool: \(name ?? "<missing>")", id: id, output: output)
            return
        }
        run(toolName: name, arguments: params?["arguments"], id: id, output: output)
    }

    private func handleBattyTools(arguments: MCPJSONValue?, id: MCPJSONValue, output: FileHandle) {
        let fields: [String: MCPJSONValue]
        switch arguments {
        case nil, .null?: fields = [:]
        case let .object(value)?: fields = value
        default:
            sendTool(texts: ["invalid arguments: arguments must be an object"], isError: true, id: id, output: output)
            return
        }
        let seeGroups = "Call \(MCPToolGroup.metaToolName) with no arguments to see the groups."
        if let unknown = fields.keys.sorted().first(where: { !["enable", "call", "arguments"].contains($0) }) {
            sendTool(texts: ["invalid arguments: unknown argument \"\(unknown)\""], isError: true, id: id, output: output)
            return
        }
        if fields["enable"] != nil, fields["call"] != nil {
            sendTool(texts: ["invalid arguments: pass `enable` or `call`, not both"], isError: true, id: id, output: output)
            return
        }
        if let call = fields["call"] {
            guard let name = call.stringValue, name != MCPToolGroup.metaToolName, catalog.tool(named: name) != nil else {
                let shown = call.stringValue.map { "\"\($0)\"" } ?? "call"
                sendTool(texts: ["unknown tool \(shown). \(seeGroups)"], isError: true, id: id, output: output)
                return
            }
            run(toolName: name, arguments: fields["arguments"], id: id, output: output)
            return
        }
        if fields["arguments"] != nil {
            sendTool(texts: ["invalid arguments: `arguments` needs `call`"], isError: true, id: id, output: output)
            return
        }
        guard let enable = fields["enable"] else {
            let listing = listing
            let groups = listing.offered.map { group -> MCPJSONValue in
                .object([
                    "name": .string(group.rawValue),
                    "description": .string(listing.description(of: group)),
                    "tools": .array(listing.toolNames(in: group).map { .string($0) }),
                    "loaded": .bool(loadedGroups.contains(group)),
                ])
            }
            sendTool(texts: [Self.prettyJSON(.object(["groups": .array(groups)]))], isError: false, id: id, output: output)
            return
        }
        let offered = listing.offered
        let allowed = offered.map(\.rawValue)
        guard case let .array(values) = enable else {
            sendTool(texts: ["invalid arguments: argument \"enable\" must be an array"], isError: true, id: id, output: output)
            return
        }
        var requested: [MCPToolGroup] = []
        for value in values {
            guard let group = value.stringValue.flatMap(MCPToolGroup.init(rawValue:)), offered.contains(group) else {
                sendTool(texts: ["invalid arguments: argument \"enable\" must be one of: \(allowed.joined(separator: ", "))"], isError: true, id: id, output: output)
                return
            }
            if !requested.contains(group) { requested.append(group) }
        }
        let added = Set(requested).subtracting(loadedGroups)
        loadedGroups.formUnion(requested)
        if !added.isEmpty {
            sendListChanged(output: output)
        }
        let names = Set(requested.flatMap(listing.toolNames))
        let tools = catalog.tools.filter { names.contains($0.name) }.map { listing.shown($0).listEntry }
        // Hints come back on every enable, so a host that dropped them recovers.
        var hintBase = listing(loaded: loadedGroups.subtracting(requested))
        var hints: [String] = []
        for group in requested {
            hints += MCPInstructions.groupHints(for: group, listing: hintBase, remoteTerminal: remoteTerminal).map(\.line)
            hintBase = hintBase.loading([group])
        }
        let result: MCPJSONValue = .object([
            "enabled": .array(requested.map { .string($0.rawValue) }),
            "tools": .array(tools),
            "hints": .array(hints.map { .string($0) }),
            "callFallback": .string("Hosts that load tool schemas on demand may need to search for or select these tools before calling them. If they aren't in your tool list, use \(MCPToolGroup.metaToolName) with call and arguments."),
        ])
        sendTool(texts: [Self.prettyJSON(result)], isError: false, id: id, output: output)
    }

    private static func prettyJSON(_ value: MCPJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private func run(toolName name: String, arguments: MCPJSONValue?, id: MCPJSONValue, output: FileHandle) {
        var callArguments: [String: MCPJSONValue] = [:]
        switch arguments {
        case nil, .null?:
            break
        case let .object(fields)?:
            callArguments = fields
        default:
            sendTool(texts: ["invalid arguments: arguments must be an object"], isError: true, id: id, output: output)
            return
        }
        let argv: [String]
        do {
            argv = try catalog.arguments(forToolName: name, callArguments: callArguments)
        } catch {
            sendTool(texts: ["invalid arguments: \(error.description)"], isError: true, id: id, output: output)
            return
        }
        let runner = runner
        inFlight[id] = Task {
            let result = await runner.run(argv)
            self.finishCall(toolName: name, result: result, id: id, output: output)
        }
    }

    private func finishCall(toolName: String, result: MCPToolRunResult, id: MCPJSONValue, output: FileHandle) {
        let cancelled = inFlight[id]?.isCancelled ?? true
        inFlight[id] = nil
        // A cancelled request gets no reply (MCP cancellation).
        guard !cancelled else { return }
        learn(from: result, toolName: toolName, output: output)
        if let signal = result.signal {
            let readOnly = catalog.tools.first { $0.name == toolName }?.annotations.readOnlyHint ?? false
            var text = "The batty command was stopped by signal \(signal) before it finished."
            if !readOnly { text += " " + UnansweredText.mayHaveBeenDone }
            if !result.stderr.isEmpty { text += "\n" + result.stderr }
            if !result.stdout.isEmpty { text += "\n" + result.stdout }
            sendTool(texts: [text], isError: true, id: id, output: output)
        } else if result.exitCode == 0 {
            sendTool(texts: Self.successTexts(stdout: result.stdout, stderr: result.stderr), isError: false, id: id, output: output)
        } else if Self.resultExitCodes.contains(result.exitCode) {
            sendTool(texts: Self.waitResultTexts(stdout: result.stdout, stderr: result.stderr), isError: false, id: id, output: output)
        } else if result.exitCode == XPCExitCode.requestFailed, let text = Self.refusalText(stderr: result.stderr, stdout: result.stdout) {
            sendTool(texts: [text], isError: true, id: id, output: output)
        } else {
            var text = "exit \(result.exitCode): \(catalog.exitCodeMeaning(result.exitCode))"
            if !result.stderr.isEmpty { text += "\n" + result.stderr }
            if !result.stdout.isEmpty { text += "\n" + result.stdout }
            sendTool(texts: [text], isError: true, id: id, output: output)
        }
    }

    /// A successful reply: stdout, plus the remote-terminal warning (without
    /// `batty: `) when the CLI printed it, so an agent sees which Mac answered.
    nonisolated static func successTexts(stdout: String, stderr: String) -> [String] {
        let warnings = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix(AgentContextNote.remoteCommandWarningPrefix) }
            .map { String($0.dropFirst("batty: ".count)) }
        guard !warnings.isEmpty else { return [stdout] }
        let warning = warnings.joined(separator: "\n")
        return stdout.isEmpty ? [warning] : [stdout, warning]
    }

    /// An exit-4 refusal as the app's message alone: each stderr line without
    /// the CLI's `batty: request failed — ` (else `batty: `) prefix, then any
    /// stdout. Nil when no stderr text remains.
    nonisolated static func refusalText(stderr: String, stdout: String) -> String? {
        let message = stderr.split(whereSeparator: \.isNewline)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                for prefix in ["batty: request failed — ", "batty: "] where trimmed.hasPrefix(prefix) {
                    return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                }
                return trimmed
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !message.isEmpty else { return nil }
        return stdout.isEmpty ? message : message + "\n" + stdout
    }

    /// Outcomes that are the command's verdict or the user's to give, not Batty failing: a
    /// normal result carrying the JSON reply, so `isError` stays for refusals.
    static let resultExitCodes: Set<Int32> = [XPCExitCode.commandFailed, XPCExitCode.waitIncomplete, XPCExitCode.awaitingUser,
                                                XPCExitCode.partlyDone]

    /// One JSON text item for a wait result: the CLI's stderr line, without
    /// `batty: `, goes into the reply as `hint`. Falls back to separate items
    /// whenever merging could lose or alter something.
    nonisolated static func waitResultTexts(stdout: String, stderr: String) -> [String] {
        let hint = stderr.split(whereSeparator: \.isNewline)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("batty: ") ? String(trimmed.dropFirst("batty: ".count)) : trimmed
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if hint.isEmpty { return stdout.isEmpty ? [] : [stdout] }
        if stdout.isEmpty { return [stderr] }
        let reply = Data(stdout.utf8)
        guard !JSONNesting.exceeds(JSONNesting.agentLimit, in: reply),
              case var .object(fields)? = try? JSONDecoder().decode(MCPJSONValue.self, from: reply),
              fields["hint"] == nil
        else { return [stdout, stderr] }
        fields["hint"] = .string(hint)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(MCPJSONValue.object(fields)),
              let text = String(data: data, encoding: .utf8)
        else { return [stdout, stderr] }
        return [text + "\n"]
    }

    /// The reply of a tool call, with what the agent should know once.
    private func sendTool(texts: [String], isError: Bool, id: MCPJSONValue, output: FileHandle) {
        let texts = texts + [notice].compactMap { $0 }
        notice = nil
        send(result: .object([
            "content": .array(texts.map { .object(["type": .string("text"), "text": .string($0)]) }),
            "isError": .bool(isError),
        ]), id: id, output: output)
    }

    private func send(result: MCPJSONValue, id: MCPJSONValue, output: FileHandle) {
        write(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]), output: output)
    }

    private func send(error code: Int, message: String, id: MCPJSONValue, output: FileHandle) {
        write(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .int(code), "message": .string(message)]),
        ]), output: output)
    }

    private func write(_ message: MCPJSONValue, output: FileHandle) {
        guard !hasEnded else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(message) else { return }
        data.append(0x0A)
        do {
            try output.write(contentsOf: data)
        } catch {
            logger.error("mcp output failed: \(String(describing: error), privacy: .public)")
        }
    }
}

/// Frames stdio input on 0x0A alone, as MCP's stdio transport specifies.
/// Foundation's `lines` also breaks at CR, NEL, LS and PS, which JSON
/// allows raw inside strings.
nonisolated struct MCPLineFramer {
    private var buffer = Data()

    mutating func append(_ byte: UInt8) -> Data? {
        guard byte == 0x0A else {
            buffer.append(byte)
            return nil
        }
        defer { buffer = Data() }
        return Self.droppingOneCarriageReturn(buffer)
    }

    mutating func finish() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : Self.droppingOneCarriageReturn(buffer)
    }

    private static func droppingOneCarriageReturn(_ line: Data) -> Data {
        line.last == 0x0D ? Data(line.dropLast()) : line
    }
}
