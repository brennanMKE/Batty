// RunningProjectLook.swift

import BelfryProtocol
import Foundation

/// The name, color and symbol that a server gives for a running Project,
/// cleaned and limited: they came over the network.
struct RunningProjectLook: Equatable {
    /// No SF Symbol's name is as long.
    private static let longestSymbolName = 128

    /// Nil when the server gave none that can be shown.
    var givenName: String?
    var color: SessionColor
    var customColorHex: String?
    var symbol: ProjectSymbol
    var customSymbolName: String?

    var name: String { givenName ?? Self.unnamed }

    static var unnamed: String { String(localized: "Unnamed Project", comment: "A Project that runs on a server, whose name can't be shown") }

    init(name: String, color: String?, icon: RunIcon?) {
        givenName = RunText.name(name)
        (self.color, customColorHex) = ProjectAppearance.resolve(color: .blue, customHex: color.flatMap(Self.hex))
        let symbolName = [icon?.symbol, icon?.fallback].compactMap(\.self).first { $0.utf8.count <= Self.longestSymbolName && ProjectSymbol.exists($0) }
        (symbol, customSymbolName) = ProjectAppearance.resolve(symbol: .default, customName: symbolName)
    }

    /// Only `#RRGGBB`, as Belfry's format has it.
    private static func hex(_ text: String) -> String? {
        text.utf8.count == 7 && text.hasPrefix("#") ? ProjectAppearance.normalizedHex(text) : nil
    }

    /// The Project behind a Session that shows `projectID` on `server`, where
    /// it isn't saved on this Mac. It is never given to the `ProjectStore`: it
    /// has no folder here, no commands and no approval.
    func project(id projectID: UUID, on server: RemoteServerRef, folder: String?) -> Project {
        let root = folder.flatMap { ProjectValidator.isRemoteFolderShape($0) ? $0 : nil } ?? "~"
        return Project(
            id: projectID, name: name, rootPath: "", color: color, symbol: symbol, customColorHex: customColorHex, customSymbolName: customSymbolName,
            remote: ProjectRemote(serverKeyHash: server.pin, serverName: server.name, rootPath: root), opensOn: .remote)
    }
}
