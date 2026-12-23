// EmptyArgument.swift

import Foundation

/// Refuses a value that is given but blank, as an unset shell variable
/// passes it, so it is never taken for "not given".
public nonisolated enum EmptyArgument {
    /// Nil when `value` is absent or has text. `name` is the option as typed,
    /// or a description of a positional argument.
    public static func message(_ value: String?, _ name: String) -> String? {
        guard let value, isBlank(value) else { return nil }
        return "\(name) is empty. Leave it out, or give a value (is a shell variable unset?)"
    }

    public static func isBlank(_ value: String) -> Bool {
        value.allSatisfy(\.isWhitespace)
    }
}
