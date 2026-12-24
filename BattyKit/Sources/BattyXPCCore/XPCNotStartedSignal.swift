// XPCNotStartedSignal.swift

/// `XPCResponse.error` for a request that the app didn't start by its
/// `XPCRequest.startBy` and never will, so nothing was done. Sent only for a
/// request with a deadline, which an older `batty` never sets.
public nonisolated enum XPCNotStartedSignal {
    public static let busy = "not started in time"
}
