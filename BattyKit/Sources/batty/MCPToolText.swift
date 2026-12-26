// MCPToolText.swift

import Foundation

/// Shorter parameter text for the MCP tool list only; `batty capabilities`
/// and `--help` keep the full CLI text. The MCP instructions already say
/// omitted ids fall back to the calling or focused Session, Tab or Pane.
nonisolated enum MCPToolText {
    private static let commandWait = "Block until `command` exits or `timeout` passes (keep it under your client's tool-call limit). Typed into a bash/zsh subshell: `exit N` reports N; `cd`/`export` don't persist. Exit 0, 9 (non-zero) or 10 (no exit status); the reply has exitCode and waitResult."
    private static let commandTimeout = "Seconds `wait` waits from when the command is typed; the shell gets 30 more to start. The command keeps running after a timeout."
    private static let notify = "Ring the Bell Feed with the exit status when the command exits."
    private static let serverWait = "Block until it listens on the port or its url answers HTTP (exit 0), its command exits non-zero (9), or it stops, exits 0 or `timeout` passes (10); waitResult says which."
    private static let serverTimeout = "Seconds `wait` waits."
    private static let force = "End a running command Batty started by closing its terminal instead of refusing; the reply doesn't wait for it to exit."
    private static let commandTabs = "Tab id (tabID from `pane_split` or `tab_new`). Pass `pane`, `tab` or both."
    private static let includeDimensions = "Add `frame` and `visibleRect` to pane objects."
    private static let ownSession = "Only your own Session (BATTY_SESSION_ID)."
    private static let layoutFile = "A layout document file path; over MCP use `layout-json`."
    private static let asInCreate = "As in `project_create`."

    private static func command(_ place: String) -> String {
        "Run this in the new \(place) instead of the default shell, via your login shell ($SHELL -l -i -c); the \(place) stays open after it exits. One line; for several commands, run a script."
    }

    /// By tool name, then schema key; "" omits the description.
    static let parameterDescriptions: [String: [String: String]] = [
        "pane_split": [
            "wait": commandWait, "timeout": commandTimeout, "notify": notify, "command": command("pane"),
            "cwd": "Working directory (an existing directory); defaults to the split pane's.",
            "unique": "Return an existing visible pane of this `view` kind instead of creating one; `path`/`pid` don't matter.",
            "pid": "Pin a process-status pane to this pid instead of the terminal's foreground process.",
            "path": "Directory a git-status pane monitors.",
            "server": "Paired server the view reads instead of this Mac (short name, hostname or 8+ hex of its pin); git-status path is on that server.",
            "view": "Pane content kind; a non-terminal `view` pane does not take focus.",
            "predicate": "`log` predicate for a logs `view` (on `server` if set); refused if empty, over 2 KiB or holding a NUL.",
            "level": "Least severe level: default, info or debug (debug needs a process or subsystem in `predicate`).",
            "direction": "",
        ],
        "tab_new": ["wait": commandWait, "timeout": commandTimeout, "notify": notify, "command": command("tab")],
        "pane_wait": [
            "timeout": "Seconds to wait from this call; a command not yet started gets 30 more to start. The command keeps running after a timeout.",
            "pane": "Pane id (from `pane_split`).", "tab": commandTabs,
        ],
        "pane_state": ["pane": "Pane id (from `pane_split`).", "tab": commandTabs],
        "pane_output": ["pane": "Pane id (from `pane_split`).", "tab": commandTabs, "tail": "Lines to return."],
        "server_start": ["wait": serverWait, "timeout": serverTimeout,
                         "cwd": "Directory the command runs in (an existing directory, absolute or relative); defaults to where `batty mcp` started."],
        "server_share": ["wait": serverWait, "timeout": serverTimeout],
        "server_serve": ["wait": serverWait, "timeout": serverTimeout,
                         "engine": "Defaults to photon when installed, else builtin; photon fails when it isn't installed."],
        "server_restart": ["wait": serverWait, "timeout": serverTimeout, "port": ""],
        "server_wait": ["timeout": "Seconds to wait.", "id": "", "port": ""],
        "server_unshare": ["port": ""],
        "server_tailnet": ["port": ""],
        "server_stop": ["port": ""],
        "server_list": ["self": ownSession],
        "pane_close": ["force": force, "pane": "Pane id to close (from `pane_split` or `list`)."],
        "session_close": ["force": force, "session": "Session id to close (from `new` or `list --json`)."],
        "tab_close": ["force": force, "tab": "Tab id to close (from `list`)."],
        "pane_show": ["id": "Pane id to show (from `list`); no fallback."],
        "tab_rename": ["tab": "Tab id; omitted, fails when the focused pane is not a terminal.", "title": ""],
        "list": [
            "scope": "Return only sessions, panes or tabs, with parent ids; omitted, the whole Window/Session/Pane/Tab tree.",
            "include-dimensions": includeDimensions, "self": ownSession,
        ],
        "session_info": ["include-dimensions": includeDimensions],
        "bell_list": ["self": ownSession, "unread": ""],
        "reminder_list": ["self": ownSession],
        "new": ["no-wait": "Return without confirming the new session.", "path": "Directory for the new session."],
        "background_apply": ["session": "Session id (the default level).", "tab": "", "pane": ""],
        "notify": ["title": "", "body": ""],
        "session_rename": ["name": "", "session": ""],
        "session_set": ["session": "", "color": "", "dark-theme": "", "light-theme": ""],
        "pane_focus": ["id": ""],
        "tab_focus": ["id": ""],
        "session_focus": ["id": ""],
        "pane_hide": ["pane": ""],
        "project_create": [
            "layout": layoutFile,
            "path": "Root folder on this Mac; need not exist (relative to where `batty mcp` started). Needed unless `from-session` or `remote-root`.",
            "color-hex": "#RRGGBB, such as the folder's accent or brand color; omit if none is clear.",
            "from-session": "Take the layout from a live Session, as Save Session as Project does; that Session joins the Project and shows its look at once.",
            "symbol-name": "Any SF Symbol name (e.g. hammer.fill); an unknown one saves with a warning and shows a folder.",
            "startup-command": "One command per terminal Tab, in slot order; the user approves them at first open.",
            "opacity": "Image opacity in percent; a first image gets 30, less for a dark image under a light Theme. Needs an image.",
            "remote": "Paired server: short name, hostname or 8+ hex of its pin.",
            "remote-root": "Its folder there, as typed: ~/… (the server's home) or absolute. Defaults to `path` ~-relative; from a Session all on one server, its folder.",
            "opens-on": "Where terminals open. Defaults to this-mac; from a Session all on one server, remote.",
            "shared": "Sync to the user's other Macs through iCloud; only if asked.",
            "color": "", "theme-dark": "", "theme-light": "",
        ],
        "project_edit": projectEdit,
        "remote_list": ["agents": "Only agents."],
        "project_open": ["server": "Paired server for this open only."],
    ]

    private static let projectEdit: [String: String] = {
        var text: [String: String] = [
            "layout-json": "A layout document as inline JSON, in the grammar of `project_create`'s `layout-json`.",
            "layout": layoutFile,
            "path": "The new root folder; need not exist.",
            "color": "", "theme-dark": "", "theme-light": "",
            "no-remote": "Clear the remote.",
            "no-shared": "Stop sharing.",
            "no-path": "Clear `path`; needs a remote.",
        ]
        for key in ["background-digest", "background-file", "background-id", "background-image", "background-set",
                    "color-hex", "from-session", "opacity", "startup-command", "symbol-name", "terminal-opacity",
                    "no-theme", "theme", "no-background", "session", "symbol",
                    "remote", "remote-root", "opens-on", "shared"] {
            text[key] = asInCreate
        }
        return text
    }()

    /// Whole sentences dropped from every MCP parameter description.
    static let droppedSentences = [
        "Falls back to BATTY_PANE_ID, then the focused pane, when omitted.",
        "Falls back to BATTY_PANE_ID, then the focused pane.",
        "Falls back to BATTY_SESSION_ID, then the focused Session.",
        "Falls back to BATTY_SESSION_ID, then the focused session, when omitted.",
        "Falls back to BATTY_TAB_ID, then the focused tab (the Session's most recently focused terminal tab when a status view is focused), when omitted.",
    ]

    /// `cliText` is already rewritten to MCP spellings; `rewrite` does the same for an override.
    static func description(tool: String, key: String, cliText: String, rewrite: (String) -> String = { $0 }) -> String {
        if let override = parameterDescriptions[tool]?[key] {
            return rewrite(override)
        }
        var text = cliText
        for sentence in droppedSentences {
            text = text.replacingOccurrences(of: " " + sentence, with: "")
            text = text.replacingOccurrences(of: sentence, with: "")
        }
        return text.trimmingCharacters(in: .whitespaces)
    }
}
