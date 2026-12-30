// ProgramLaunchGuard.swift

import Foundation
import Testing

/// Called by `BattyTestBootstrap` before each `Process` starts, on the thread that starts it.
/// Nil lets it start.
@_cdecl("batty_program_refusal")
package nonisolated func battyProgramRefusal(_ executable: NSString, _ arguments: NSArray, _ directory: NSString) -> NSString? {
    guard let refusal = ProgramLaunchGuard.refusal(
        executable: executable as String, arguments: arguments.map { "\($0)" }, directory: directory as String) else { return nil }
    let stack = Thread.callStackSymbols.dropFirst(3).prefix(25).joined(separator: "\n")
    Issue.record("\(refusal); inject a fake\n\(stack)")
    return refusal as NSString
}

/// What a unit test may start: the few tools of macOS named here, `git` outside the folders in the
/// user's home, and what it made in the temporary directory. A test that starts anything else fails,
/// and the program doesn't run. It can't see what a script given to a shell starts, nor `posix_spawn`.
package nonisolated enum ProgramLaunchGuard {
    private static let systemFolders = ["/bin", "/usr/bin"]
    /// Add a tool only if it can't change the user's settings or files by itself, open a window,
    /// make macOS ask for a permission, or end a process.
    private static let allowedTools: Set = [
        "bash", "cat", "chmod", "codesign", "echo", "env", "false", "sh", "sleep", "stty", "true", "vmmap", "xcode-select", "xcrun", "zsh",
    ]

    /// Where tests put a program that must not be found. Nothing on a Mac is there.
    private static let imaginaryFolders = ["/fake", "/nonexistent"]

    package static func refusal(executable: String, arguments: [String], directory: String = "/") -> String? {
        let path = resolved(executable)
        if (imaginaryFolders + [NSTemporaryDirectory()]).contains(where: { isInside(path, $0) }) { return nil }
        let folder = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard systemFolders.contains(folder), allowedTools.contains(name) else {
            return "a unit test must not start \(executable)"
        }
        guard name == "env" else { return nil }
        let command = arguments.drop { $0.hasPrefix("-") || $0.contains("=") }
        guard let program = command.first else { return nil }
        if program == "git" { return gitRefusal(Array(command.dropFirst()), directory: directory) }
        if program.contains("/") { return refusal(executable: program, arguments: Array(command.dropFirst()), directory: directory) }
        return allowedTools.contains(program) ? nil : "a unit test must not start \(program)"
    }

    /// The home folder itself is allowed after `-C`: a Git Status Pane made without a folder reads it, in
    /// many tests, and Batty's scans change nothing there.
    private static func gitRefusal(_ arguments: [String], directory: String) -> String? {
        if arguments.contains("--global") { return "a unit test must not use the user's git settings" }
        let named = zip(arguments, arguments.dropFirst()).filter { $0.0 == "-C" }.map { resolved($0.1) }
        let folders = named.isEmpty ? [resolved(directory)] : named.filter { $0 != resolved(NSHomeDirectory()) }
        let refused = folders.first { isInside($0, NSHomeDirectory()) && !isInside($0, NSTemporaryDirectory()) }
        return refused.map { "a unit test must not run git in \($0)" }
    }

    private static func isInside(_ path: String, _ folder: String) -> Bool {
        let folder = resolved(folder)
        return path == folder || path.hasPrefix(folder + "/")
    }

    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
