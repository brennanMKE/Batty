// SessionEditCommands.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty session rename`: the Sidebar's Rename, or with `--reset` its
/// Reset Name.
struct SessionRenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename a session, or reset it to its automatic name.",
        discussion: """
        Give a new name, or --reset to return the session to its automatic \
        name. A name pins the title, as renaming in the Sidebar does. Prints \
        nothing unless --json. An unknown session id exits 4.
        """,
        helpNames: .long
    )

    static let nameOrResetMessage = "give a name or --reset, not both"
    static let blankNameMessage = "the name can't be empty"

    @Argument(help: "The new name.")
    var name: String?

    @Option(name: .long, help: "Session id. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.")
    var session: String?

    @Flag(name: .long, help: "Reset the session to its automatic name.")
    var reset = false

    @Flag(name: .long, help: "Emit the session's title, color and Theme as JSON.")
    var json = false

    func validate() throws {
        guard (name != nil) != reset else { throw ValidationError(Self.nameOrResetMessage) }
        if let name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError(Self.blankNameMessage)
        }
    }

    nonisolated func makeRequest(sessionID: UUID?) -> SessionRenameRequest {
        SessionRenameRequest(sessionID: sessionID, name: reset ? nil : name)
    }

    nonisolated func run() throws {
        try runEditVerb(verb: XPCVerb.sessionRename, request: makeRequest(sessionID: try resolveTargetSessionID(flag: session)), replyType: SessionEditReply.self, json: json)
    }
}

extension SessionRenameCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(
            properties: [
                "name": CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "The new name.", required: false),
                "session": CapabilitiesPropertyPayload(cliKind: .option, names: ["--session"], type: "string", description: "Session id. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.", required: false),
                "reset": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--reset"], type: "boolean", description: "Reset the session to its automatic name.", required: false, defaultValue: "false"),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the session's title, color and Theme as JSON.", required: false, defaultValue: "false"),
            ],
            conflicts: [.mutuallyExclusive(["name", "reset"], description: nameOrResetMessage)]
        )
    }
}

/// `batty session set`: the Sidebar's Set Color, Reset Color, Set Session
/// Theme and Clear Session Theme.
struct SessionSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set or reset a session's color and Theme.",
        discussion: """
        --color picks a palette color and --reset-color returns the session \
        to automatic colors. --theme sets one Theme for Dark and Light \
        appearance; --dark-theme and --light-theme set one slot and keep the \
        other; --no-theme follows the Settings Theme again. Theme names \
        ignore case. Every value is checked before anything changes. Prints \
        nothing unless --json. An unknown session id or Theme exits 4.
        """,
        helpNames: .long
    )

    static let needsOptionMessage = "give at least one of --color, --reset-color, --theme, --dark-theme, --light-theme or --no-theme"
    static let colorMessage = "--color and --reset-color can't be used together"
    static let themeMessage = "use --theme, --dark-theme/--light-theme or --no-theme, not more than one"

    @Option(name: .long, help: "Session id. Falls back to BATTY_SESSION_ID, then the focused session, when omitted.")
    var session: String?

    @Option(name: .long, help: "A palette color: \(ProjectVocabulary.colorNames.joined(separator: ", ")).")
    var color: String?

    @Flag(name: .long, help: "Return the session to automatic colors.")
    var resetColor = false

    @Option(name: .long, help: "A Theme for both Dark and Light appearance.")
    var theme: String?

    @Option(name: .long, help: "The Theme for Dark appearance.")
    var darkTheme: String?

    @Option(name: .long, help: "The Theme for Light appearance.")
    var lightTheme: String?

    @Flag(name: .long, help: "Follow the Settings Theme (clears the session's Theme).")
    var noTheme = false

    @Flag(name: .long, help: "Emit the session's title, color and Theme as JSON.")
    var json = false

    func validate() throws {
        guard color != nil || resetColor || theme != nil || darkTheme != nil || lightTheme != nil || noTheme else {
            throw ValidationError(Self.needsOptionMessage)
        }
        if color != nil, resetColor { throw ValidationError(Self.colorMessage) }
        if [theme != nil, darkTheme != nil || lightTheme != nil, noTheme].filter({ $0 }).count > 1 {
            throw ValidationError(Self.themeMessage)
        }
        if let color, !ProjectVocabulary.colorNames.contains(color.lowercased()) {
            throw ValidationError("--color must be one of \(ProjectVocabulary.colorNames.joined(separator: ", "))")
        }
    }

    nonisolated func makeRequest(sessionID: UUID?) -> SessionSetRequest {
        SessionSetRequest(sessionID: sessionID, color: color?.lowercased(), resetColor: resetColor, theme: theme, darkTheme: darkTheme, lightTheme: lightTheme, clearTheme: noTheme)
    }

    nonisolated func run() throws {
        try runEditVerb(verb: XPCVerb.sessionSet, request: makeRequest(sessionID: try resolveTargetSessionID(flag: session)), replyType: SessionEditReply.self, json: json)
    }
}

extension SessionSetCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        func option(_ key: String, _ description: String, enumValues: [String]? = nil) -> CapabilitiesPropertyPayload {
            CapabilitiesPropertyPayload(cliKind: .option, names: ["--\(key)"], type: "string", description: description, required: false, enumValues: enumValues)
        }
        func flag(_ key: String, _ description: String) -> CapabilitiesPropertyPayload {
            CapabilitiesPropertyPayload(cliKind: .flag, names: ["--\(key)"], type: "boolean", description: description, required: false, defaultValue: "false")
        }
        return CapabilitiesInputSchemaPayload(
            properties: [
                "session": option("session", "Session id. Falls back to BATTY_SESSION_ID, then the focused session, when omitted."),
                "color": option("color", "A palette color.", enumValues: ProjectVocabulary.colorNames),
                "reset-color": flag("reset-color", "Return the session to automatic colors."),
                "theme": option("theme", "A Theme for both Dark and Light appearance."),
                "dark-theme": option("dark-theme", "The Theme for Dark appearance."),
                "light-theme": option("light-theme", "The Theme for Light appearance."),
                "no-theme": flag("no-theme", "Follow the Settings Theme (clears the session's Theme)."),
                "json": flag("json", "Emit the session's title, color and Theme as JSON."),
            ],
            conflicts: [
                .mutuallyExclusive(["color", "reset-color"], description: colorMessage),
                .mutuallyExclusive(["theme", "dark-theme", "no-theme"], description: themeMessage),
                .mutuallyExclusive(["theme", "light-theme", "no-theme"], description: themeMessage),
            ]
        )
    }
}
