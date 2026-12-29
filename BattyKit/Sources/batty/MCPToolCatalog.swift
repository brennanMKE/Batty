// MCPToolCatalog.swift

import BattyXPCCore
import Foundation

nonisolated struct MCPTool: Sendable, Equatable {
    let name: String
    let description: String
    let inputSchema: MCPJSONValue
    let annotations: CapabilitiesAnnotationsPayload
    let verb: CapabilitiesVerbPayload

    var listEntry: MCPJSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object(listedAnnotations),
        ])
    }

    /// Hints at their MCP spec defaults (readOnly false, destructive true,
    /// idempotent false, openWorld true) are omitted; destructive and
    /// idempotent mean nothing for a read-only tool.
    private var listedAnnotations: [String: MCPJSONValue] {
        var hints: [String: MCPJSONValue] = [:]
        if annotations.readOnlyHint {
            hints["readOnlyHint"] = .bool(true)
        } else {
            if !annotations.destructiveHint { hints["destructiveHint"] = .bool(false) }
            if annotations.idempotentHint { hints["idempotentHint"] = .bool(true) }
        }
        if !annotations.openWorldHint { hints["openWorldHint"] = .bool(false) }
        return hints
    }
}

nonisolated enum MCPArgumentError: Error, Equatable, CustomStringConvertible {
    case unknownArgument(String)
    case wrongType(String, expected: String)
    case notInEnum(String, allowed: [String])
    case belowMinimum(String, minimum: Int)
    case aboveMaximum(String, maximum: Int)
    case containsNUL(String)
    case missingRequired(String)
    case missingOneOf([String])

    var description: String {
        switch self {
        case let .unknownArgument(name): "unknown argument \"\(name)\""
        case let .wrongType(name, expected): "argument \"\(name)\" must be a \(expected)"
        case let .notInEnum(name, allowed): "argument \"\(name)\" must be one of: \(allowed.joined(separator: ", "))"
        case let .belowMinimum(name, minimum): "argument \"\(name)\" must be at least \(minimum)"
        case let .aboveMaximum(name, maximum): "argument \"\(name)\" must be at most \(maximum)"
        case let .containsNUL(name): "argument \"\(name)\" must not contain a NUL character (U+0000)"
        case let .missingRequired(name): "missing required argument \"\(name)\""
        case let .missingOneOf(names): "pass exactly one of \(names.map { "\"\($0)\"" }.joined(separator: " or "))"
        }
    }
}

/// The MCP view of `batty capabilities`: one tool per verb, built from the
/// same payload so the two can't drift. Pure; running a tool is the runner's job.
nonisolated struct MCPToolCatalog: Sendable {
    static let excludedVerbPaths: Set<String> = ["mcp", "agent install", "agent context"]

    /// Never a tool parameter: every call asks for JSON when the verb has it.
    static let jsonProperty = "json"

    let payload: CapabilitiesPayload
    let tools: [MCPTool]
    /// The tools that are listed differently where a request goes to the user's Batty, by name.
    private let remoteTools: [String: MCPTool]

    init(payload: CapabilitiesPayload) {
        self.payload = payload
        self.tools = payload.verbs
            .filter { !Self.excludedVerbPaths.contains($0.name) }
            .map { Self.tool(for: $0) }
        self.remoteTools = Dictionary(uniqueKeysWithValues: payload.verbs
            .filter { MCPRemoteTools.unavailable[$0.name] != nil || MCPRemoteTools.notes[$0.name] != nil || MCPRemoteTools.choosesBatty($0) }
            .map { Self.tool(for: $0, isRemote: true) }
            .map { ($0.name, $0) })
    }

    /// `tool` as a remote terminal with a channel lists it.
    func remoteVersion(of tool: MCPTool) -> MCPTool { remoteTools[tool.name] ?? tool }

    static func toolName(forVerbPath verbPath: String) -> String {
        verbPath.replacingOccurrences(of: " ", with: "_")
    }

    func tool(named name: String) -> MCPTool? {
        tools.first { $0.name == name }
    }

    func verb(forToolName name: String) -> CapabilitiesVerbPayload? {
        tool(named: name)?.verb
    }

    func exitCodeMeaning(_ code: Int32) -> String {
        payload.exitCodes.first { $0.code == code }?.meaning ?? "Unknown exit code."
    }

    /// MCP text names the tool's own parameters by schema key (`` `timeout` ``);
    /// `capabilities` and `--help` keep the CLI spelling.
    private static func tool(for verb: CapabilitiesVerbPayload, isRemote: Bool = false) -> MCPTool {
        let name = toolName(forVerbPath: verb.name)
        var hidden = hiddenKeys(verb).union((isRemote ? MCPRemoteTools.unavailable : MCPRemoteTools.remoteOnly)[verb.name] ?? [])
        if !isRemote || !MCPRemoteTools.choosesBatty(verb) { hidden.insert(RemoteTargetOption.key) }
        let spellings = MCPParameterText.spellings(for: verb, hidden: hidden)
        let mcpText = { (text: String) in MCPParameterText.rewrite(text, spellings: spellings) }
        var description = mcpText(verb.abstract)
        if let notes = (isRemote ? MCPRemoteTools.notes[verb.name] : nil) ?? verb.agentNotes {
            description += "\n\n" + mcpText(notes)
        }
        let constraints = verb.inputSchema.constraintDescriptions(excluding: hidden).map(mcpText)
        if !constraints.isEmpty {
            description += "\n\nConstraints:\n" + constraints.map { "- \($0)" }.joined(separator: "\n")
        }
        var properties: [String: MCPJSONValue] = [:]
        for (key, property) in verb.inputSchema.properties where !hidden.contains(key) {
            var schema: [String: MCPJSONValue] = ["type": .string(property.type)]
            let text = (isRemote ? MCPRemoteTools.description(of: key, verb: verb.name) : nil)
                ?? MCPToolText.description(tool: name, key: key, cliText: mcpText(property.description), rewrite: mcpText)
            if !text.isEmpty {
                schema["description"] = .string(text)
            }
            if property.type == "array" {
                schema["items"] = .object(["type": .string("string")])
            }
            if let values = (isRemote ? MCPRemoteTools.enumValues(of: key, verb: verb.name) : nil) ?? property.enumValues {
                schema["enum"] = .array(values.map(MCPJSONValue.string))
            }
            if let minimum = property.minimum {
                schema["minimum"] = .int(minimum)
            }
            if let maximum = property.maximum {
                schema["maximum"] = .int(maximum)
            }
            if let value = property.defaultValue, let typed = typedDefault(value, type: property.type), typed != .bool(false) {
                schema["default"] = typed
            }
            properties[key] = .object(schema)
        }
        let required = requiredKeys(verb, hidden: hidden).sorted()
        var schema: [String: MCPJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map(MCPJSONValue.string))
        }
        return MCPTool(
            name: name,
            description: description,
            inputSchema: .object(schema),
            annotations: verb.annotations,
            verb: verb
        )
    }

    /// CLI aliases of another parameter, hidden so the tool shows one name.
    static let cliOnlyAliases: [String: Set<String>] = ["session remind": ["note"]]

    /// Parameters that only the CLI has, because the tool list has no room for them (#1013).
    static let cliOnly: [String: Set<String>] = ["remote terminate": ["project", "force"]]

    /// By verb: what no list has and a call from an older client may still pass.
    private static let unlisted = ["project create", "project edit"].reduce(into: [String: [String: CapabilitiesPropertyPayload]]()) {
        $0[$1] = ProjectWriteOptions.unlistedProperties
    }

    /// What a call must have: also the only one that is left of several to choose from.
    private static func requiredKeys(_ verb: CapabilitiesVerbPayload, hidden: Set<String>) -> [String] {
        verb.inputSchema.required.filter { !hidden.contains($0) } + verb.inputSchema.conflicts.compactMap { conflict in
            guard conflict.kind == .exactlyOne, let parameters = conflict.parameters, parameters.contains(where: hidden.contains) else { return nil }
            let left = parameters.filter { !hidden.contains($0) }
            return left.count == 1 ? left[0] : nil
        }
    }

    /// Parameters a tool never exposes: `json`, deprecated no-ops, `cliOnlyAliases` and `cliOnly`.
    static func hiddenKeys(_ verb: CapabilitiesVerbPayload) -> Set<String> {
        var keys: Set<String> = [jsonProperty]
        keys.formUnion(cliOnlyAliases[verb.name] ?? [])
        keys.formUnion(cliOnly[verb.name] ?? [])
        for (key, property) in verb.inputSchema.properties where property.deprecated == true {
            keys.insert(key)
        }
        return keys
    }

    private static func typedDefault(_ value: String, type: String) -> MCPJSONValue? {
        switch type {
        case "boolean": Bool(value).map(MCPJSONValue.bool)
        case "integer": Int(value).map(MCPJSONValue.int)
        // A whole number stays `.int`, the form it decodes back to from JSON.
        case "number": Int(value).map(MCPJSONValue.int) ?? Double(value).map(MCPJSONValue.double)
        default: .string(value)
        }
    }

    /// Validates a `tools/call`'s arguments and builds the argv for the verb:
    /// options as `--long=value`, boolean flags only when true, an enum-flag
    /// as its own spelling, an array option as one `--long=value` per element,
    /// `--json` when available, the positional (each element
    /// of an array positional as its own argument) last after `--`.
    func arguments(forToolName name: String, callArguments: [String: MCPJSONValue]) throws(MCPArgumentError) -> [String] {
        guard let verb = verb(forToolName: name) else { throw .unknownArgument(name) }
        let properties = verb.inputSchema.properties.merging(Self.unlisted[verb.name] ?? [:]) { listed, _ in listed }
        let hidden = Self.hiddenKeys(verb)
        for (key, value) in callArguments {
            guard !hidden.contains(key), let property = properties[key] else { throw .unknownArgument(key) }
            try Self.validate(value, for: property, named: key)
        }
        for key in Self.requiredKeys(verb, hidden: hidden) where callArguments[key] == nil {
            throw .missingRequired(key)
        }
        for conflict in verb.inputSchema.conflicts where conflict.kind == .exactlyOne {
            let parameters = conflict.parameters ?? []
            if parameters.filter({ callArguments[$0]?.isSet ?? false }).count != 1 {
                throw .missingOneOf(parameters)
            }
        }

        var argv = verb.name.split(separator: " ").map(String.init)
        var positional: [String] = []
        for key in callArguments.keys.sorted() {
            guard let property = properties[key], let value = callArguments[key] else { continue }
            switch property.cliKind {
            case .positional:
                if case let .array(elements) = value {
                    positional = elements.map(\.argumentText)
                } else {
                    positional = [value.argumentText]
                }
            case .option:
                if case let .array(elements) = value {
                    argv += elements.map { "\(Self.longName(property))=\($0.argumentText)" }
                } else {
                    argv.append("\(Self.longName(property))=\(value.argumentText)")
                }
            case .flag:
                if case let .bool(isSet) = value {
                    if isSet { argv.append(Self.longName(property)) }
                } else if case let .string(choice) = value, let spelling = property.enumValueNames?[choice]?.last {
                    argv.append(spelling)
                }
            }
        }
        if properties[Self.jsonProperty] != nil && !Self.jsonExcluded(by: callArguments, conflicts: verb.inputSchema.conflicts) {
            argv.append("--json")
        }
        if !positional.isEmpty {
            argv += ["--"] + positional
        }
        return argv
    }

    private static func longName(_ property: CapabilitiesPropertyPayload) -> String {
        property.names.first { $0.hasPrefix("--") } ?? property.names.first ?? ""
    }

    private static func jsonExcluded(by callArguments: [String: MCPJSONValue], conflicts: [CapabilitiesConstraintPayload]) -> Bool {
        conflicts.contains { conflict in
            guard conflict.kind == .mutuallyExclusive, let parameters = conflict.parameters, parameters.contains(jsonProperty) else { return false }
            return parameters.contains { $0 != jsonProperty && (callArguments[$0]?.isSet ?? false) }
        }
    }

    private static func validate(_ value: MCPJSONValue, for property: CapabilitiesPropertyPayload, named key: String) throws(MCPArgumentError) {
        switch (property.type, value) {
        case ("boolean", .bool):
            break
        case let ("integer", .int(number)):
            if let minimum = property.minimum, number < minimum { throw .belowMinimum(key, minimum: minimum) }
            if let maximum = property.maximum, number > maximum { throw .aboveMaximum(key, maximum: maximum) }
        case let ("number", .int(number)):
            if let maximum = property.maximum, number > maximum { throw .aboveMaximum(key, maximum: maximum) }
        case let ("number", .double(number)):
            if let maximum = property.maximum, !(number <= Double(maximum)) { throw .aboveMaximum(key, maximum: maximum) }
        case let ("string", .string(text)):
            if text.contains("\0") { throw .containsNUL(key) }
            if let allowed = property.enumValues, !allowed.contains(text) { throw .notInEnum(key, allowed: allowed) }
        case let ("array", .array(elements)):
            // Array properties are string lists (a trailing `-- <command…>`).
            for element in elements {
                guard case let .string(text) = element else { throw .wrongType(key, expected: "array of strings") }
                if text.contains("\0") { throw .containsNUL(key) }
            }
        default:
            throw .wrongType(key, expected: property.type)
        }
    }
}

private nonisolated extension MCPJSONValue {
    var argumentText: String {
        switch self {
        case let .string(text): text
        case let .int(number): String(number)
        case let .double(number): String(number)
        case let .bool(flag): String(flag)
        case .null, .array, .object: ""
        }
    }

    var isSet: Bool {
        switch self {
        case let .bool(flag): flag
        case .null: false
        default: true
        }
    }
}
