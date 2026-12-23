// EmptyArgumentValidation.swift

import ArgumentParser
import BattyCLICore

/// Called from `validate()`, so an empty value is a usage error (exit 64)
/// before anything contacts Batty.
nonisolated func refuseEmpty(_ values: [(value: String?, name: String)]) throws {
    for (value, name) in values {
        if let message = EmptyArgument.message(value, name) { throw ValidationError(message) }
    }
}
