// AppStateStore+ProjectEndCLI.swift

import BattyXPCCore
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AppStateStore+ProjectEndCLI")

/// `batty remote terminate --project` (#1022): End Project for a program. It is the End of
/// `AppStateStore+ProjectEnd.swift`, with a refusal in place of the question.
extension AppStateStore {
    static let agentProjectEndOffMessage = "agents may not end a running Project; turn on \"Let agents open remote terminals as controller\" in Settings › Advanced › Remote Terminals (Preview), or choose End Project in Batty"

    func remoteEndProjectForCLI(_ typed: String, server typedServer: String?, isForced: Bool, caller: UUID? = nil) async -> Result<RemoteProjectEndReply, RemoteErrorPayload> {
        if let refusal = remoteCLIRefusal() { return .failure(refusal) }
        guard featureFlags.projectRuns else { return .failure(.local(RemoteErrorPayload.featureOffKind, "--project isn't available in this build")) }
        // In the app this takes a question that only the user can answer.
        guard SettingsPreference.remoteAgentControlEnabled(defaults: preferences) else {
            return .failure(.local(RemoteErrorPayload.agentControlOffKind, Self.agentProjectEndOffMessage))
        }
        guard let typedServer else { return .failure(.local("invalid-request", "--project needs --server")) }
        let server: RemoteServerRef
        switch await remoteCLIServers(named: typedServer) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let found):
            guard let one = found.first else { return .failure(.local(RemoteErrorPayload.serverNotFoundKind, "no server named \(typedServer)")) }
            server = one
        }
        let (key, name): (ProjectRunKey, String)
        switch await runningProject(called: typed, on: server) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let found): (key, name) = found
        }
        guard let news = await endProjectForProgram(key, name: name, on: server, isForced: isForced, caller: caller) else {
            return .failure(.local(RemoteErrorPayload.projectNotEndedKind, "Batty is ending \"\(name)\" on \(server.name) already, or asks the user about it. This command ended nothing."))
        }
        return Self.reply(to: news, project: name, projectID: key.projectID, server: server.name)
    }

    /// By id, or by the name that Batty shows for it: a saved Project's own, else its run's. Two
    /// with one name are refused, also when only one of them runs.
    private func runningProject(called typed: String, on server: RemoteServerRef) async -> Result<(ProjectRunKey, String), RemoteErrorPayload> {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return .failure(.local("invalid-request", "--project needs a Project's name or id")) }
        if let problem = projectFileProblemForXPC() { return .failure(.local("projects-unreadable", problem)) }
        _ = await runningProjects.ask(server.pin).value
        let answer = runningProjects.server(server.pin)
        let isKnown = answer?.status == .answered
        let running = (answer?.rows ?? []).map { (id: $0.id.projectID, name: projectStore.project(id: $0.id.projectID)?.name ?? $0.name) }
        func isCalled(_ name: String) -> Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).compare(typed, options: .caseInsensitive) == .orderedSame }
        var found: [UUID: String] = [:]
        for project in projectStore.projects where isCalled(project.name) { found[project.id] = project.name }
        for project in running where isCalled(project.name) { found[project.id] = project.name }
        // An id goes before a name that looks like one, unless nothing has that id.
        if let id = UUID(uuidString: typed), found.isEmpty || projectStore.project(id: id) != nil || running.contains(where: { $0.id == id }) {
            let name = projectStore.project(id: id)?.name ?? running.first { $0.id == id }?.name ?? RunningProjectLook.unnamed
            return .success((ProjectRunKey(projectID: id, pin: server.pin), name))
        }
        if found.count > 1 {
            let ids = found.keys.map(\.uuidString).sorted().joined(separator: ", ")
            return .failure(.local(RemoteErrorPayload.ambiguousKind, "more than one Project is called \"\(typed)\"; give the id of one: \(ids)"))
        }
        guard let (id, name) = found.first else {
            let message = isKnown ? "no Project named \"\(typed)\" is saved here or runs on \(server.name)"
                : "no saved Project named \"\(typed)\", and \(server.name) didn't say what runs there"
            return .failure(.local(RemoteErrorPayload.projectNotFoundKind, message))
        }
        return .success((ProjectRunKey(projectID: id, pin: server.pin), name))
    }

    /// `ended` only on the server's word for all of it. What isn't known is never called running.
    static func reply(to news: ProjectEndNews, project: String, projectID: UUID, server: String) -> Result<RemoteProjectEndReply, RemoteErrorPayload> {
        typealias Terminal = RemoteProjectEndReply.Terminal
        func terminals(_ ended: ProjectRunEnded, without left: Set<String> = []) -> [Terminal] {
            ended.terminals.filter { !left.contains($0.key) }.map { Terminal(id: $0.key, name: $0.value) }.sorted { ($0.name, $0.id ?? "") < ($1.name, $1.id ?? "") }
        }
        func reply(_ state: RemoteProjectEndReply.State, ended: [Terminal] = [], remaining: [Terminal] = [], note: String? = nil) -> Result<RemoteProjectEndReply, RemoteErrorPayload> {
            .success(RemoteProjectEndReply(server: server, project: project, projectID: projectID, state: state, ended: ended, remaining: remaining, note: note))
        }
        let words = news.problem(project: project, server: server)?.message
        switch news {
        case .outcome(.ended(let ended)):
            return reply(.ended, ended: terminals(ended))
        case .outcome(.unclear):
            return reply(.unknown, note: words)
        case .outcome(.partly(let ended, let remaining)):
            return Self.reply(to: .notEndedYet(ended, left: [:], remaining: remaining), project: project, projectID: projectID, server: server)
        case .notEndedYet(let ended, let left, let remaining):
            let why = remaining?.mayNotEnd == true ? "\(server) doesn't let this Mac end it" : "\(server) couldn't end it"
            let refused = remaining.map { zip($0.terminals, $0.names).map { Terminal(id: $0, name: $1, reason: why) } } ?? []
            let still = left.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.map { Terminal(id: $0.key, name: $0.value, reason: "told to end, and still running") }
            return reply(.running, ended: terminals(ended, without: Set(left.keys)), remaining: refused + still, note: words)
        case .refused(let refusal, let summary):
            let would = summary.rows.map { Terminal(id: $0.id, name: $0.name, reason: $0.detail) }
            let staying = summary.staying.map { Terminal(id: $0.terminal, name: $0.name, reason: "\(server) doesn't let this Mac end it") }
            let hidden = summary.hidden > 0 ? " \(summary.hidden) more can't be seen from this Mac and would go on running." : ""
            let more = hidden + (summary.unsavedRemark.map { " \($0)" } ?? "")
            let count = summary.rows.count == 1 ? "1 terminal" : "\(summary.rows.count) terminals"
            return switch refusal {
            case .inUse:
                reply(.running, remaining: would + staying, note: "\"\(project)\" is in use on \(server), so nothing was ended. With --force \(count) would end, with everything that runs in \(summary.rows.count == 1 ? "it" : "them").\(more)")
            case .changed:
                reply(.running, remaining: would + staying, note: "\"\(project)\" changed on \(server) since it was looked at, so nothing was ended. This is what runs now.\(more)")
            case .unanswered:
                reply(.unknown, remaining: would + staying, note: "\(server) didn't answer. These still ran a moment later, but the request may still arrive. Nothing more was sent.\(hidden)")
            }
        case .outcome(.cancelled):
            return .failure(.local(RemoteErrorPayload.projectNotEndedKind, "Batty couldn't ask \(server) in time, or Remote Terminals was turned off. Nothing was ended."))
        case .outcome(.failed(.failed(let error))):
            var refusal = RemoteErrorPayload(RemoteTerminalError(error, operation: .runEnd, serverName: server))
            if let words { refusal.message = words }
            return .failure(refusal)
        case .outcome:
            return .failure(.local(RemoteErrorPayload.projectNotEndedKind, words ?? "Nothing was ended."))
        }
    }
}
