// AppServiceClient+EditVerbs.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

nonisolated extension AppServiceClient {
    static func call<Request: Encodable, Reply: Decodable & Sendable>(verb: String, request: Request, endpoint: NSXPCListenerEndpoint, timeout: TimeInterval) -> Outcome<Reply> {
        perform(verb: verb, requestPayload: try? JSONEncoder().encode(request), endpoint: endpoint, timeout: timeout, logLabel: verb)
    }
}

/// Sends one #0703 edit verb and maps the outcome to the CLI's exit codes:
/// a declined request exits 4. With `json` the reply is printed as JSON;
/// otherwise `printPlain` prints it, or nothing.
nonisolated func runEditVerb<Request: Encodable, Reply: Codable & Sendable>(
    verb: String, request: Request, replyType: Reply.Type, timeout: TimeInterval = 5, json: Bool,
    printPlain: (Reply) -> Void = { _ in }
) throws {
    let endpoint = try resolveProjectAppEndpoint()
    let outcome: AppServiceClient.Outcome<Reply> = AppServiceClient.call(verb: verb, request: request, endpoint: endpoint, timeout: timeout)
    switch outcome {
    case .success(let reply):
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(reply), let text = String(data: data, encoding: .utf8) else {
                fputs("batty: failed to encode the reply as JSON\n", stderr)
                throw ExitCode.failure
            }
            print(text)
        } else {
            printPlain(reply)
        }
    case .unreachable:
        fputs("batty: app unavailable\n", stderr)
        throw ExitCode(XPCExitCode.appUnavailable)
    case .requestFailed(let message):
        fputs("batty: request failed — \(message)\n", stderr)
        throw ExitCode(XPCExitCode.requestFailed)
    case .appTerminated:
        fputs("batty: app terminated\n", stderr)
        throw ExitCode(XPCExitCode.sessionTerminated)
    }
}

/// `--tab` flag → `BATTY_TAB_ID` → nil (the app's focused Tab).
nonisolated func resolveTabFlag(_ flag: String?) throws -> UUID? {
    switch BattyTargetResolver.resolve(flag: flag, environmentKey: .tabID) {
    case let .success(id):
        return id
    case let .failure(.malformedFlag(raw)):
        fputs("batty: invalid --tab id: \(raw)\n", stderr)
        throw ExitCode.failure
    }
}

/// The close verbs' target (#0734): `--<flagName> <id>` or `--self`, never a
/// fallback. Neither or both is caught earlier by `validateCloseTarget`.
nonisolated func resolveCloseTarget(flag: String?, isSelf: Bool, flagName: String, environmentKey: BattyContextEnvironmentKey) throws -> UUID {
    switch BattyTargetResolver.resolveCloseTarget(flag: flag, isSelf: isSelf, environmentKey: environmentKey) {
    case let .success(id):
        return id
    case let .failure(.malformedFlag(raw)):
        fputs("batty: invalid --\(flagName) id: \(raw)\n", stderr)
        throw ExitCode.failure
    case .failure(.selfOutsideBatty):
        fputs("batty: --self needs \(environmentKey.rawValue); run it inside a Batty pane or pass --\(flagName) <id>\n", stderr)
        throw ExitCode.validationFailure
    case .failure(.missingTarget), .failure(.flagAndSelf):
        fputs("batty: pass --\(flagName) <id> or --self\n", stderr)
        throw ExitCode.validationFailure
    }
}

nonisolated func validateCloseTarget(flag: String?, isSelf: Bool, missing: String, both: String) throws {
    if flag == nil && !isSelf { throw ValidationError(missing) }
    if flag != nil && isSelf { throw ValidationError(both) }
}

nonisolated func parseUUIDFlag(_ raw: String?, name: String) throws -> UUID? {
    guard let raw else { return nil }
    guard let id = UUID(uuidString: raw) else {
        fputs("batty: invalid --\(name) id: \(raw)\n", stderr)
        throw ExitCode.failure
    }
    return id
}
