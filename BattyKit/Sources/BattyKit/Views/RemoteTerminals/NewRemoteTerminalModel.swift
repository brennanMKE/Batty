// NewRemoteTerminalModel.swift

import Foundation
import Observation

/// File › New Remote Terminal…: a server and an optional folder.
@MainActor
@Observable
final class NewRemoteTerminalModel {
    static let lastServerPinKey = RemoteCreateMemory.lastServerPinKey

    let servers: [RemoteServerRef]
    var selectedPin: String?
    var folder = ""

    @ObservationIgnored private let defaults: UserDefaults

    init(servers: [RemoteServerRef], preselectedPin: String?, focusedTabPin: String?, folder: String = "", defaults: UserDefaults = .standard) {
        self.servers = servers
        self.folder = folder
        self.defaults = defaults
        let pins = Set(servers.map(\.pin))
        let candidates = [preselectedPin, focusedTabPin, RemoteCreateMemory.defaultServerPin(defaults), defaults.string(forKey: Self.lastServerPinKey)]
        selectedPin = candidates.compactMap { $0 }.first { pins.contains($0) } ?? servers.first?.pin
    }

    var selectedServer: RemoteServerRef? { servers.first { $0.pin == selectedPin } }

    /// The folder is the server's path, sent as typed (no `~` expansion).
    func request() -> (RemoteServerRef, RemoteTerminalRequest)? {
        guard let server = selectedServer else { return nil }
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        return (server, .create(workingDirectory: trimmed.isEmpty ? nil : trimmed, command: nil, labels: [:]))
    }

    /// True when a Tab opened.
    func open(using opener: (RemoteServerRef, RemoteTerminalRequest, UUID?) -> TabRuntime?, paneID: UUID?) -> Bool {
        guard let (server, request) = request(), opener(server, request, paneID) != nil else { return false }
        var folder: String?
        if case .create(let workingDirectory, _, _, _, _) = request { folder = workingDirectory }
        RemoteCreateMemory.record(pin: server.pin, folder: folder, defaults: defaults)
        return true
    }
}
