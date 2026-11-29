// AppXPCService+Bell.swift

import BattyXPCCore
import Foundation

extension AppXPCService {
    /// The `bell` verbs and `sessionMute` (#0704).
    @MainActor
    static func bellResponse(verb: String, payload: Data?, store: AppStateStore) -> XPCResponse {
        let decoder = JSONDecoder()
        switch verb {
        case XPCVerb.bellList:
            guard let payload, let request = try? decoder.decode(BellListRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed bell list request")
            }
            return reply(store.bellListForXPC(request))
        case XPCVerb.bellClear:
            guard let payload, let request = try? decoder.decode(BellClearRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed bell clear request")
            }
            return reply(store.markBellsSeenForXPC(request.target).map { BellClearReply(marked: $0, target: request.target) })
        case XPCVerb.bellJump:
            guard let entry = store.jumpToLatestUnreadBell() else {
                return reply(Result<BellJumpReply, BellCLIError>.success(BellJumpReply(jumped: false)))
            }
            return reply(Result<BellJumpReply, BellCLIError>.success(
                BellJumpReply(jumped: true, id: entry.id, sessionID: entry.sessionID, paneID: entry.paneID, tabID: entry.tabID)))
        case XPCVerb.sessionMute:
            guard let payload, let request = try? decoder.decode(SessionMuteRequest.self, from: payload) else {
                return XPCResponse(ok: false, error: "malformed session mute request")
            }
            return reply(store.setSessionMutedForXPC(sessionID: request.sessionID, muted: request.muted))
        default:
            return XPCResponse(ok: false, error: "unknown verb \(verb)")
        }
    }

    private static func reply<T: Encodable>(_ result: Result<T, BellCLIError>) -> XPCResponse {
        switch result {
        case .success(let value):
            guard let data = try? JSONEncoder().encode(value) else {
                return XPCResponse(ok: false, error: "failed to encode reply")
            }
            return XPCResponse(ok: true, payload: data)
        case .failure(let error):
            return XPCResponse(ok: false, error: error.message)
        }
    }
}
