// Photon.swift

import Foundation

/// Finds PhotonHTTP's `photon` executable (#0693). Never runs a shell: the
/// caller's `PATH`, then the installer's locations.
public nonisolated enum PhotonExecutableLocator {
    public static func candidates(searchPath: String?, home: String) -> [String] {
        let fromPath = (searchPath ?? "").split(separator: ":").filter { !$0.isEmpty }.map { "\($0)/photon" }
        let fallbacks = ["/usr/local/bin/photon", "\(home)/.local/bin/photon", "/opt/homebrew/bin/photon"]
        var seen = Set<String>()
        return (fromPath + fallbacks).filter { seen.insert($0).inserted }
    }

    public static func locate(
        searchPath: String?,
        home: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = isExecutableRegularFile
    ) -> URL? {
        candidates(searchPath: searchPath, home: home).first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }

    public static func isExecutableRegularFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

/// The only command line Batty runs `photon` with.
public nonisolated enum PhotonServeCommand {
    public static func arguments(photon: URL, root: String, port: UInt16) -> [String] {
        [photon.path, "serve", root, "--host", "127.0.0.1", "--port", "\(port)"]
    }
}
