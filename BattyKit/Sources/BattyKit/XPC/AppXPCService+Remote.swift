// AppXPCService+Remote.swift

import BattyXPCCore
import Foundation

extension AppXPCService {
    /// The `batty remote` verbs (#0834). A refusal is an `ok: false` reply
    /// carrying a `RemoteErrorPayload`, with its message in `error` for a CLI
    /// that doesn't read the payload.
    @MainActor
    static func remoteResponse(verb: String, payload: Data?, store: AppStateStore) async -> XPCResponse {
        func decode<T: Decodable>(_ type: T.Type) -> T? {
            payload.flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        let malformed = XPCResponse(ok: false, error: "malformed \(verb) request")
        switch verb {
        case XPCVerb.remoteServers:
            return remoteReply(await store.remoteServersForCLI())
        case XPCVerb.remoteList:
            guard let request = decode(RemoteListRequest.self) else { return malformed }
            return remoteReply(await store.remoteListForCLI(request))
        case XPCVerb.remoteOutput:
            guard let request = decode(RemoteOutputRequest.self) else { return malformed }
            return remoteReply(await store.remoteOutputForCLI(request))
        case XPCVerb.remoteUsage:
            guard let request = decode(RemoteUsageRequest.self) else { return malformed }
            return remoteReply(await store.remoteUsageForCLI(request))
        case XPCVerb.remoteOpen:
            guard let request = decode(RemoteOpenRequest.self) else { return malformed }
            return remoteReply(await store.remoteOpenForCLI(request))
        case XPCVerb.remoteAttach:
            guard let request = decode(RemoteAttachRequest.self) else { return malformed }
            return remoteReply(await store.remoteAttachForCLI(request))
        case XPCVerb.remoteTerminate:
            guard let request = decode(RemoteTerminateRequest.self) else { return malformed }
            if let project = request.project { return remoteReply(await store.remoteEndProjectForCLI(project, server: request.server, isForced: request.force == true, caller: request.callerPaneID)) }
            return remoteReply(await store.remoteTerminateForCLI(request))
        case XPCVerb.remoteSet:
            guard let request = decode(RemoteSetRequest.self) else { return malformed }
            return remoteReply(await store.remoteSetForCLI(request))
        default:
            return XPCResponse(ok: false, error: "unknown verb \(verb)")
        }
    }

    static func remoteReply<T: Encodable>(_ result: Result<T, RemoteErrorPayload>) -> XPCResponse {
        switch result {
        case .success(let value):
            guard let data = try? JSONEncoder().encode(value) else {
                return XPCResponse(ok: false, error: "failed to encode reply")
            }
            return XPCResponse(ok: true, payload: data)
        case .failure(let error):
            return XPCResponse(ok: false, payload: try? JSONEncoder().encode(error), error: error.message)
        }
    }
}
