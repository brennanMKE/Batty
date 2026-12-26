// RunMemberControl.swift

import BelfryProtocol
import Foundation

/// Whether a Tab on a terminal of a running Project may control it at once.
/// The one rule for that: a run holds terminals that other Macs, and other
/// apps of this Mac, started and may be using.
nonisolated enum RunMemberControl: Sendable, Equatable {
    /// Free: attach as controller, but only while nobody else has control.
    case control
    /// `mayTake`: the server lets this Mac take control when the user asks.
    case watch(mayTake: Bool)

    var mayTake: Bool {
        switch self {
        case .control: true
        case .watch(let mayTake): mayTake
        }
    }

    /// `hadControl`: this Tab had control until its connection dropped.
    /// `ownStreamMayRemain`: the server may still count its last stream, so
    /// control by this Mac's key can be this Tab's own. It matters only for a
    /// stream without a name. Such a one is otherwise another program's with the
    /// same key, as an older `belfry control`, and the server's `ifUncontrolled`
    /// doesn't protect it.
    static func of(_ info: TerminalInfo, device: DeviceInfo, myClient: String, hadControl: Bool, ownStreamMayRemain: Bool) -> RunMemberControl {
        let permissions = RemoteDevicePermissions(names: device.permissions)
        guard permissions.contains(.controlOwn) else { return .watch(mayTake: false) }
        let isThisMacs = if case .device(_, device.keyHash) = info.creator { true } else { false }
        guard isThisMacs || permissions.contains(.controlOthers) else { return .watch(mayTake: false) }
        // The server would let any program with this Mac's key type there. A
        // program's own terminal still asked for nobody else.
        if info.controllerPolicy.restrictsControlToCreator, !isThisMacs || info.parent != nil { return .watch(mayTake: false) }
        switch RemoteAttachRole.control(of: info, myKeyHash: device.keyHash, myClient: myClient) {
        case .held, .otherProgram: return .watch(mayTake: true)
        case .mine where !ownStreamMayRemain: return .watch(mayTake: true)
        case .mine, .own, .free: break
        }
        // A program made it to use itself, so only the user takes it.
        if !hadControl, info.parent != nil || RemoteAgentLabels.of(info) != nil { return .watch(mayTake: true) }
        return .control
    }
}
