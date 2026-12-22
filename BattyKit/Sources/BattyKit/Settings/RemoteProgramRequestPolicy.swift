// RemoteProgramRequestPolicy.swift

import BattyChannelCore

/// What Batty does when a program in a terminal on a paired server sends a request (`batty/1`).
/// No value lets a Show or Change verb through without asking.
nonisolated enum RemoteProgramRequestPolicy: String, CaseIterable, Sendable {
    case ask, never

    enum Decision: Sendable, Equatable {
        case answer, ask, refuse
    }

    static let `default`: RemoteProgramRequestPolicy = .ask

    func decision(for kind: ChannelVerb.Kind) -> Decision {
        switch (self, kind) {
        case (.ask, .tell): .answer
        case (.ask, .show), (.ask, .change): .ask
        case (.never, .tell), (.never, .show), (.never, .change): .refuse
        }
    }
}
