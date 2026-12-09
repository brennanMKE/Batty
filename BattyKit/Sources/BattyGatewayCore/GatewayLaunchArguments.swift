// GatewayLaunchArguments.swift

public nonisolated enum GatewayLaunchArguments: Equatable, Sendable {
    case serve
    case selfCheck

    /// Anything unrecognised serves; the caller logs it.
    public static func parse(_ arguments: [String]) -> GatewayLaunchArguments {
        Array(arguments.dropFirst()) == ["--self-check"] ? .selfCheck : .serve
    }
}
