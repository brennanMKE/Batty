// RemoteServerAccess.swift

import BelfryProtocol
import Foundation

/// Belfry's `DevicePermissions`, parsed from `DeviceInfo.permissions`. The app doesn't link
/// `BelfryIdentity`; a test checks the two tables match.
public nonisolated struct RemoteDevicePermissions: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let controlOwn = RemoteDevicePermissions(rawValue: 1 << 0)
    public static let observeOthers = RemoteDevicePermissions(rawValue: 1 << 1)
    public static let observeLocal = RemoteDevicePermissions(rawValue: 1 << 2)
    public static let mcp = RemoteDevicePermissions(rawValue: 1 << 3)
    public static let logs = RemoteDevicePermissions(rawValue: 1 << 4)
    /// With `controlOwn`: see, control and end terminals that others created (Belfry 0016).
    public static let controlOthers = RemoteDevicePermissions(rawValue: 1 << 5)

    /// Wire names in Belfry's bit order.
    public static let named: [(name: String, permission: RemoteDevicePermissions)] = [
        ("controlOwn", .controlOwn), ("observeOthers", .observeOthers), ("observeLocal", .observeLocal), ("mcp", .mcp), ("logs", .logs),
        ("controlOthers", .controlOthers),
    ]

    /// Names this build doesn't know are ignored.
    public init(names: [String]) {
        self = Self.named.filter { names.contains($0.name) }.reduce(into: []) { $0.formUnion($1.permission) }
    }

    public var names: [String] {
        Self.named.filter { contains($0.permission) }.map(\.name)
    }
}

public nonisolated enum RemoteTerminalAction: String, Sendable, CaseIterable {
    case create, control, end, forget, observe
}

/// What this Mac may do on a paired server, and whether the server needs a sign-in. Actions the
/// device can't take are hidden, not disabled.
public nonisolated struct RemoteServerAccess: Equatable, Sendable {
    public let permissions: RemoteDevicePermissions
    public let deviceKeyHash: String?
    public let account: AccountRequirements?
    /// This app's Belfry client name, for `RemoteTerminalOwnership.isOwn`.
    public let clientName: String

    /// Either may be nil when its call failed. Without device info no permissions are known,
    /// so nothing is offered.
    public init(server: ServerInfo?, device: DeviceInfo?, clientName: String = BelfryTerminalTags.currentClientName) {
        self.clientName = clientName
        permissions = device.map { RemoteDevicePermissions(names: $0.permissions) } ?? []
        deviceKeyHash = device?.keyHash
        account = server?.account
    }

    public var signInRequired: Bool { account != nil }

    /// Belfry's `logs/1` needs both bits; without them the server doesn't list it in `hello`
    /// and refuses an open with `notPermitted`, even when it serves logs.
    public var readsLogs: Bool { permissions.isSuperset(of: [.controlOwn, .logs]) }

    public var offeredActions: Set<RemoteTerminalAction> {
        guard deviceKeyHash != nil else { return [] }
        var actions: Set<RemoteTerminalAction> = [.observe]
        if permissions.contains(.controlOwn) { actions.formUnion([.create, .control, .end, .forget]) }
        return actions
    }

    /// Belfry's permission table for one terminal, by key. `create` isn't per terminal.
    /// `control` also needs the terminal to be this app's own (`RemoteTerminalOwnership.isOwn`),
    /// so a same-key terminal from another client is observed, never controlled from here;
    /// `end`, `forget` and `observe` keep Belfry's key-only rule, since none reconnects.
    public func offers(_ action: RemoteTerminalAction, on terminal: TerminalInfo) -> Bool {
        guard let deviceKeyHash, action != .create else { return false }
        if action == .control, !RemoteTerminalOwnership.isOwn(terminal, myKeyHash: deviceKeyHash, myClient: clientName) { return false }
        if action == .control || action == .observe, !terminal.isAttachable { return false }
        if action == .observe { return maySee(terminal) }
        guard case .device(_, deviceKeyHash) = terminal.creator else { return false }
        return permissions.contains(.controlOwn)
    }

    /// Whether the permissions let this Mac observe `terminal`, whatever its kind and state are.
    func maySee(_ terminal: TerminalInfo) -> Bool {
        guard let deviceKeyHash else { return false }
        switch terminal.creator {
        case .device(_, deviceKeyHash): return true
        case .device, .unknown: return permissions.contains(.observeOthers)
        case .local, nil: return permissions.contains(.observeLocal)
        }
    }

    /// One line per fact, for the paired server's row in Settings.
    public var settingsLines: [String] {
        var lines: [String] = []
        if permissions.contains(.controlOwn) {
            lines.append(String(localized: "Can create terminals", comment: "Settings: a paired server lets this Mac create terminals"))
        }
        if permissions.contains(.observeOthers) {
            lines.append(String(localized: "Can observe other Macs' terminals", comment: "Settings: a paired server lets this Mac observe terminals other devices created"))
        }
        if permissions.contains(.observeLocal) {
            lines.append(String(localized: "Can observe terminals opened on the server", comment: "Settings: a paired server lets this Mac observe terminals its own user opened"))
        }
        if permissions.isDisjoint(with: [.controlOwn, .observeOthers, .observeLocal]) {
            lines.append(String(localized: "Observe only", comment: "Settings: a paired server lets this Mac only observe its own terminals"))
        }
        if signInRequired {
            lines.append(String(localized: "Sign-in required", comment: "Settings: a paired server is bound to an account and needs a sign-in"))
        }
        return lines
    }
}
