// RemoteProgramRequestPolicy.swift

import BattyChannelCore

/// What Batty does when a program in a terminal on a paired server sends a request (`batty/1`).
/// No value lets a Show or Change verb through without asking.
nonisolated enum RemoteProgramRequestPolicy: String, CaseIterable, Sendable {
    /// Stored under the name it had when it asked for every change, so that older versions read it.
    case allow = "ask"
    case never

    enum Decision: Sendable, Equatable {
        case answer, perform, ask, refuse
    }

    static let `default`: RemoteProgramRequestPolicy = .allow

    func decision(for kind: ChannelVerb.Kind) -> Decision {
        switch (self, kind) {
        case (.allow, .tell): .answer
        case (.allow, .edit): .perform
        case (.allow, .show), (.allow, .change): .ask
        case (.never, .tell), (.never, .edit), (.never, .show), (.never, .change): .refuse
        }
    }
}
