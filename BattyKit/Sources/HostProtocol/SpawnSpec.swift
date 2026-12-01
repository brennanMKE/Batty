// SpawnSpec.swift

import Foundation

/// Everything needed to start one Terminal Session's process on a new PTY.
/// Built by the app, so a spawner (in-process or a helper) stays generic.
public nonisolated struct SpawnSpec: Codable, Sendable, Equatable {
    public var path: String
    public var argv: [String]
    public var env: [String: String]
    public var cwd: String
    public var cols: UInt16
    public var rows: UInt16

    public init(path: String, argv: [String], env: [String: String], cwd: String, cols: UInt16, rows: UInt16) {
        self.path = path
        self.argv = argv
        self.env = env
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
    }
}
