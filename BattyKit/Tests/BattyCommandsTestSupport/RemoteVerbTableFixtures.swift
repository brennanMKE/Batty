// RemoteVerbTableFixtures.swift

import BattyCLICore

nonisolated enum RemoteVerbTableFixtures {
    static let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
    static let channelClient: Set<String> = ["id", "list", "session info", "session rename", "session set", "tab rename", "background list", "background apply",
                                             "project create", "project edit", "project list", "project open",
                                             "session remind", "reminder list", "reminder cancel", "session mute", "session unmute", "terminal show",
                                             "session focus", "pane focus", "tab focus", "pane hide", "pane show",
                                             "session close", "bell list", "bell clear", "bell jump"]
    /// Done with the server's Belfry, and shown by the Batty that controls the terminal.
    static let paneClient: Set<String> = ["pane split", "tab new", "new", "pane close", "tab close", "pane wait", "pane state", "pane output",
                                          "server start", "server serve", "server list", "server wait", "server stop"]
}
