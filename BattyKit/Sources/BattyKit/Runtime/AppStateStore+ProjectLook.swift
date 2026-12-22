// AppStateStore+ProjectLook.swift

import BattyXPCCore
import Foundation

extension AppStateStore {
    /// Reads the hosted and downloaded image records once per reply.
    func projectLooksBuilder() -> (Project) -> ProjectLookPayload {
        let identity = tabImageIdentity
        let hosted = HostedImageStore.records(in: identity.hostedDirectory)
        let cached = DownloadedImageIndex.entries(in: identity.downloadedDirectory)
        return { Self.look(of: $0, hostedRecords: hosted, cacheEntries: cached) }
    }

    static func look(of project: Project, hostedRecords: [HostedImageRecord], cacheEntries: [DownloadedImageEntry]) -> ProjectLookPayload {
        ProjectLookPayload(
            color: "\(project.color)",
            colorHex: project.customColorHex,
            symbol: project.symbol.rawValue,
            symbolName: project.customSymbolName,
            themeDark: project.theme?.dark,
            themeLight: project.theme?.light,
            background: project.background.map { backgroundLook($0, hostedRecords: hostedRecords, cacheEntries: cacheEntries) },
            tabCount: project.tabCount,
            startupCommandCount: project.startupCommandCount,
            runStartupCommandsOnOpen: project.runStartupCommandsOnOpen)
    }

    private static func backgroundLook(
        _ background: TerminalBackgroundSettings, hostedRecords: [HostedImageRecord], cacheEntries: [DownloadedImageEntry]
    ) -> ProjectBackgroundLookPayload {
        let terminalOpacity = percent(background.terminalOpacity)
        guard let path = background.imagePath else {
            return ProjectBackgroundLookPayload(id: nil, digest: nil, name: nil, opacity: nil, terminalOpacity: terminalOpacity)
        }
        let image = ProjectTabImage.derive(path: path, hostedRecords: hostedRecords, cacheEntries: cacheEntries)
        let id: String? = switch image {
        case .hosted(let url, _): url.absoluteString
        case .custom(let digest, _): digest
        case nil: nil
        }
        return ProjectBackgroundLookPayload(
            id: id, digest: TerminalBackgroundImageImporter.digest(ofPath: path),
            name: image?.name ?? fileTitle(path),
            opacity: percent(background.imageOpacity), terminalOpacity: terminalOpacity)
    }

    private static func fileTitle(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    /// The name of the picture at `path`, as `project list` gives it.
    func pictureName(path: String) -> String {
        let identity = tabImageIdentity
        return ProjectTabImage.derive(
            path: path, hostedRecords: HostedImageStore.records(in: identity.hostedDirectory),
            cacheEntries: DownloadedImageIndex.entries(in: identity.downloadedDirectory))?.name ?? Self.fileTitle(path)
    }

    private static func percent(_ value: Double) -> Int { Int((value * 100).rounded()) }
}
