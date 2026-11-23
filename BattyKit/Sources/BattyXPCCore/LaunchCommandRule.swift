// LaunchCommandRule.swift

/// A launch command becomes one `key = value` line of libghostty's config,
/// which is newline-delimited, so it must not contain a line break.
public nonisolated enum LaunchCommandRule {
    public static let newlineError = "--command can't contain a newline; put the commands in a script file and run that, or join them with ';' or '&&'"

    public static func containsLineBreak(_ command: String) -> Bool {
        command.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
    }

    public static func refusal(_ command: String?) -> String? {
        guard let command, containsLineBreak(command) else { return nil }
        return newlineError
    }
}
