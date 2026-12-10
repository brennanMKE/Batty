// ReadFromMenu.swift

import Foundation

/// The view Pane header's Read from submenu: *This Mac*, then each paired
/// server, the Pane's current source checked.
nonisolated enum ReadFromMenu {
    struct Item: Equatable, Sendable {
        let source: PaneSource
        let title: String
        let isChecked: Bool
        let identifier: String
    }

    static let menuIdentifier = "pane-read-from"
    static let thisMacIdentifier = "pane-read-from.this-mac"

    /// Kinds whose Pane can switch between this Mac and a server in place.
    /// Process Status only while it follows a Tab, a name or nothing, and
    /// never a dev server's Pane (``canSwitch(kind:processTarget:isDevServerPane:)``).
    static let switchableKinds: Set<PaneContentKind> = [.systemMetrics, .processStatus, .logs]

    /// Kinds `PaneRuntime.makeContent(for:source:)` builds server content
    /// for, a real view or a placeholder; `pane split --server` accepts these.
    static let serverKinds: Set<PaneContentKind> = [.systemMetrics, .gitStatus, .processStatus, .logs]

    static func serverIdentifier(_ name: String) -> String {
        "pane-read-from.server.\(name)"
    }

    /// A pinned pid means nothing on the other machine, so it never switches.
    static func processTargetCanSwitch(_ target: ProcessStatusPaneContent.Target?) -> Bool {
        if case .pinned = target { return false }
        return true
    }

    static func canSwitch(kind: PaneContentKind, processTarget: ProcessStatusPaneContent.Target?, isDevServerPane: Bool) -> Bool {
        guard switchableKinds.contains(kind) else { return false }
        guard kind == .processStatus else { return true }
        return processTargetCanSwitch(processTarget) && !isDevServerPane
    }

    /// Empty means no Read from item at all. `gateOpen` already requires a
    /// paired server (`SettingsPreference.remoteViewsEnabled`).
    static func items(kind: PaneContentKind, current: PaneSource, gateOpen: Bool, servers: [RemoteServerRef], defaultPin: String?,
                      processTarget: ProcessStatusPaneContent.Target? = nil, isDevServerPane: Bool = false) -> [Item] {
        guard gateOpen, canSwitch(kind: kind, processTarget: processTarget, isDevServerPane: isDevServerPane) else { return [] }
        var ordered = RemoteCreateRule.menuOrder(servers, defaultPin: defaultPin, lastUsedPin: nil)
        if let currentServer = current.server, !ordered.contains(where: { $0.pin == currentServer.pin }) {
            ordered.append(currentServer)
        }
        let thisMac = Item(source: .thisMac, title: "This Mac", isChecked: current == .thisMac, identifier: thisMacIdentifier)
        return [thisMac] + ordered.map { server in
            Item(source: .server(server), title: server.name, isChecked: current.server?.pin == server.pin, identifier: serverIdentifier(server.name))
        }
    }
}

/// How `--server <name>` names a paired server, tier by tier: the exact
/// short name (case-insensitive, trimmed), else an exact full hostname of
/// one of its addresses (case-insensitive), else a prefix of its pin of at
/// least `minimumPinPrefix` hex characters, so a script survives a rename.
/// The first tier with any match decides; more than one match in it is an
/// error naming the candidates, never a guess.
nonisolated enum RemoteViewServerMatch {
    static let minimumPinPrefix = 8

    enum Tier: Equatable, Sendable {
        case shortName
        case hostname
        case pinPrefix
    }

    enum Failure: Error, Equatable, Sendable {
        case empty
        case noServers
        case unknown(String, paired: [String])
        case ambiguous(String, matches: [String], by: Tier)

        var message: String {
            switch self {
            case .empty:
                "--server needs a server's short name"
            case .noServers:
                "no paired servers; pair one in Settings › Advanced › Remote Terminals (Preview)"
            case .unknown(let typed, let paired):
                "no paired server named \"\(typed)\" (paired: \(paired.joined(separator: ", ")))"
            case .ambiguous(let typed, let matches, let tier):
                "\"\(typed)\" matches more than one paired server (\(matches.joined(separator: ", "))); \(Self.hint(tier))"
            }
        }

        private static func hint(_ tier: Tier) -> String {
            switch tier {
            case .shortName: "rename one in Settings"
            case .hostname: "use its short name"
            case .pinPrefix: "use more of the pin or its short name"
            }
        }
    }

    /// `hostnames` is pin → the hosts of that server's addresses
    /// (`RemoteServerDirectory.hostnames`).
    static func resolve(_ typed: String, servers: [RemoteServerRef], hostnames: [String: [String]] = [:]) -> Result<RemoteServerRef, Failure> {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failure(.empty) }
        guard !servers.isEmpty else { return .failure(.noServers) }

        func same(_ a: String, _ b: String) -> Bool {
            a.caseInsensitiveCompare(b) == .orderedSame
        }
        let host = name.hasSuffix(".") ? String(name.dropLast()) : name
        let pinPrefix = name.lowercased()
        let isPinPrefix = pinPrefix.count >= minimumPinPrefix && pinPrefix.allSatisfy(\.isHexDigit)
        let tiers: [(Tier, (RemoteServerRef) -> Bool)] = [
            (.shortName, { same($0.name, name) }),
            (.hostname, { server in
                (hostnames[server.pin] ?? []).contains { same($0.hasSuffix(".") ? String($0.dropLast()) : $0, host) }
            }),
            (.pinPrefix, { isPinPrefix && $0.pin.lowercased().hasPrefix(pinPrefix) }),
        ]
        for (tier, matches) in tiers {
            let found = servers.filter(matches)
            if found.count == 1 { return .success(found[0]) }
            if found.count > 1 { return .failure(.ambiguous(name, matches: found.map(\.name), by: tier)) }
        }
        return .failure(.unknown(name, paired: servers.map(\.name)))
    }
}
