// TopologyBackgroundReader.swift

import Foundation

/// Reports a level's background for one topology build. A class, so the record
/// files it reads once are shared down the whole walk.
@MainActor
final class TopologyBackgroundReader {
    private struct Value {
        let imagePath: String?
        let imageID: String?
        let imageName: String?
        let opacity: Int?
        let terminalOpacity: Int
    }

    private let identity: TabImageIdentity
    private var records: (hosted: [HostedImageRecord], cached: [DownloadedImageEntry])?

    init(identity: TabImageIdentity) {
        self.identity = identity
    }

    /// Nil when nothing in the chain has a value, so the level shows Settings.
    func payload(own: TerminalBackgroundSettings?, effective: EffectiveBackground?, includeEffective: Bool) -> TopologyBackgroundPayload? {
        guard let effective, let source = Self.sourceName(effective.source) else { return nil }
        let mine = own.map(value)
        let shown = includeEffective ? value(effective.value) : nil
        return TopologyBackgroundPayload(
            effectiveSource: source,
            ownImagePath: mine?.imagePath, ownImageID: mine?.imageID, ownImageName: mine?.imageName,
            ownOpacity: mine?.opacity, ownTerminalOpacity: mine?.terminalOpacity,
            effectiveImagePath: shown?.imagePath, effectiveImageID: shown?.imageID, effectiveImageName: shown?.imageName,
            effectiveOpacity: shown?.opacity, effectiveTerminalOpacity: shown?.terminalOpacity)
    }

    private static func sourceName(_ source: BackgroundSource) -> String? {
        switch source {
        case .tab: "tab"
        case .pane: "pane"
        case .session: "session"
        case .project, .settings: nil
        }
    }

    private func value(_ settings: TerminalBackgroundSettings) -> Value {
        let path = settings.imagePath
        var imageID: String?
        var imageName = path.map { ((($0 as NSString).lastPathComponent) as NSString).deletingPathExtension }
        if let path, TerminalBackgroundImageImporter.digest(ofPath: path) != nil {
            let loaded = records ?? (HostedImageStore.records(in: identity.hostedDirectory), DownloadedImageIndex.entries(in: identity.downloadedDirectory))
            records = loaded
            switch ProjectTabImage.derive(path: path, hostedRecords: loaded.hosted, cacheEntries: loaded.cached) {
            case .hosted(let url, let name):
                imageID = url.absoluteString
                imageName = name
            case .custom(let digest, let name):
                imageID = digest
                imageName = name
            case nil:
                break
            }
        }
        return Value(
            imagePath: path,
            imageID: imageID,
            imageName: imageName,
            opacity: path == nil ? nil : TerminalBackgroundSettings.percent(settings.imageOpacity),
            terminalOpacity: TerminalBackgroundSettings.percent(settings.terminalOpacity))
    }
}
