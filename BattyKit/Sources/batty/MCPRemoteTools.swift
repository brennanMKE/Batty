// MCPRemoteTools.swift

import BattyXPCCore

/// How a tool is listed where its verb goes to the Batty showing a remote terminal: without the
/// parameters that can't be sent there. Only the list is shorter. A call that passes one all the
/// same gets the command's own message.
nonisolated enum MCPRemoteTools {
    /// By verb: what its `channelRequest()` refuses, or leaves out with a note.
    static let unavailable: [String: Set<String>] = [
        "project create": project,
        "project edit": project.union(["no-path", "no-remote"]),
        "background apply": ["pane", "background-id", "background-digest", "background-file"],
        "list": ["include-dimensions"],
        "session info": ["include-dimensions"],
    ]

    private static let project: Set<String> = [
        "path", "preset", "layout", "layout-json", "startup-command", "background-id", "background-digest", "background-file",
    ]

    static let notes = [
        "project create": "Always pass from-session. symbol/color for a named choice (green, hammer); symbol-name/color-hex for anything else, such as the folder's accent. The user saves it in the Project Editor.",
        "project edit": "Only the Project of this terminal's Session. Fields not given keep their values; from-session replaces the layout. The user saves it in the Project Editor.",
    ]

    /// By verb and schema key. `project_edit` refers to `project_create` for these.
    static let descriptions = [
        "project create": [
            "remote": "This server's name.",
            "remote-root": "The Project's folder on this server: ~/… or absolute. From a Session all on it, defaults to its folder.",
            "opens-on": "Open its terminals on this server; the default from a Session all on it.",
        ],
    ]

    /// By verb and schema key.
    static let enumValues = [
        "project create": ["opens-on": [ProjectOpensOnOption.remote.rawValue]],
        "project edit": ["opens-on": [ProjectOpensOnOption.remote.rawValue]],
    ]
}
