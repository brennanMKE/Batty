// PaneSource.swift

/// Where a view Pane reads its data: this Mac, or a paired Belfry server by key pin.
public nonisolated enum PaneSource: Sendable, Hashable {
    case thisMac
    case server(RemoteServerRef)

    public var server: RemoteServerRef? {
        if case .server(let server) = self { server } else { nil }
    }
}
