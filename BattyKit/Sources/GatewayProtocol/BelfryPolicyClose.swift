// BelfryPolicyClose.swift

import BelfryProtocol

/// What a 1008 from a Belfry server means. Belfry closes for good with it (this
/// device was unpaired, the server's owner changed) and also for limits that
/// pass by themselves, and tells them apart only by the reason.
public nonisolated enum BelfryPolicyClose {
    /// The domain of a `GatewayCallError.transport` made from a data connection's close code.
    public static let dataConnectionDomain = "BelfryDataConnection"

    /// Whether connecting again can't help. False for a reason Batty doesn't
    /// know: retrying it slowly does less harm than ending everything.
    public static func isFinal(reason: String) -> Bool {
        switch reason {
        case BelfryCloseReason.deviceUnpaired, BelfryCloseReason.ownerChanged, BelfryCloseReason.ownerRemoved,
             "this device is not paired":
            true
        default:
            reason.hasPrefix("not permitted")
        }
    }

    /// Whether the server says that this Mac isn't paired with it: the reason
    /// of a 1008, or the text of a refusal.
    public static func meansNotPaired(reason: String) -> Bool {
        let prefix = "not permitted: "
        let text = reason.hasPrefix(prefix) ? String(reason.dropFirst(prefix.count)) : reason
        return text == "device unpaired" || text == "this device is not paired"
    }
}
