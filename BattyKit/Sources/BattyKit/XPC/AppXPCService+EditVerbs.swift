// AppXPCService+EditVerbs.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppXPCService+EditVerbs")

extension AppXPCService {
    /// The #0703 edit verbs: `session rename/set`, `tab rename/close`,
    /// `reminder list/cancel` and `background apply`.
    @MainActor
    static func editVerbResponse(verb: String, payload: Data?, store: AppStateStore) async -> XPCResponse {
        switch verb {
        case XPCVerb.sessionRename:
            guard let request = decode(SessionRenameRequest.self, payload) else { return malformed("session rename") }
            return respond(verb, await store.sessionRenameForXPC(request))
        case XPCVerb.sessionSet:
            guard let request = decode(SessionSetRequest.self, payload) else { return malformed("session set") }
            return respond(verb, store.sessionSetForXPC(request))
        case XPCVerb.tabRename:
            guard let request = decode(TabRenameRequest.self, payload) else { return malformed("tab rename") }
            let outcome = store.tabRenameForXPC(request)
            guard case .success(let reply) = outcome, store.tabRuntime(id: reply.tabID)?.titleOverride == nil else {
                return respond(verb, outcome)
            }
            return respond(verb, CLIOutcome.success(await store.settledTabRename(reply)))
        case XPCVerb.tabClose:
            guard let request = decode(TabCloseRequest.self, payload) else { return malformed("tab close") }
            guard let id = request.tabID ?? store.focusedTabIDFallback() else { return failure(verb, "no tab to target") }
            let bells = store.bellFeed.rowCounts(matchingTabIDs: [id])
            let running = store.tabRuntime(id: id)?.runningTrackedCommand
            switch store.closeTabForXPC(id: id, force: request.force ?? false) {
            case .closed(let paneClosed, let sessionClosed):
                return respond(verb, CLIOutcome.success(TabCloseReply(tabID: id, paneClosed: paneClosed, sessionClosed: sessionClosed, removedBellCount: bells.total, removedUnreadBellCount: bells.unread, endedCommand: (request.force ?? false) ? running : nil)))
            case .unknownTab:
                return failure(verb, "unknown tab id")
            case .needsConfirmation:
                return failure(verb, CloseRefusal.message(scope: "tab", commands: running.map { [$0] } ?? []))
            case .refusedLastTab:
                return failure(verb, "refusing to close the app's last tab")
            }
        case XPCVerb.reminderList:
            guard let request = decode(ReminderListRequest.self, payload) else { return malformed("reminder list") }
            return respond(verb, store.reminderListForXPC(request))
        case XPCVerb.reminderCancel:
            guard let request = decode(ReminderCancelRequest.self, payload) else { return malformed("reminder cancel") }
            return respond(verb, store.reminderCancelForXPC(request))
        case XPCVerb.backgroundApply:
            guard let request = decode(BackgroundApplyRequest.self, payload) else { return malformed("background apply") }
            return respond(verb, await store.backgroundApplyForXPC(request))
        default:
            return failure(verb, "unknown verb")
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ payload: Data?) -> T? {
        payload.flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private static func malformed(_ name: String) -> XPCResponse {
        logger.error("editVerbResponse: malformed or missing \(name, privacy: .public) request")
        return XPCResponse(ok: false, error: "malformed \(name) request")
    }

    private static func failure(_ verb: String, _ message: String) -> XPCResponse {
        logger.error("editVerbResponse \(verb, privacy: .public): \(message, privacy: .public)")
        return XPCResponse(ok: false, error: message)
    }

    private static func respond<Reply: Encodable>(_ verb: String, _ outcome: CLIOutcome<Reply>) -> XPCResponse {
        switch outcome {
        case .success(let reply):
            guard let data = try? JSONEncoder().encode(reply) else { return failure(verb, "failed to encode reply") }
            logger.info("editVerbResponse \(verb, privacy: .public) -> ok")
            return XPCResponse(ok: true, payload: data)
        case .failure(let message):
            return failure(verb, message)
        }
    }
}
