# Batty

**A native Mac terminal for running coding agents**

Run Claude Code, Codex and your own shells side by side, on this Mac or your other computers. Built on [Ghostty](https://github.com/ghostty-org/ghostty). Free, no account, no telemetry.

![Batty with six Projects shown as colored icons in the sidebar, an agent working over a picture of the Golden Gate Bridge, System Metrics and a second agent.](website/assets/batty-projects-icons.jpg)

*Six Projects, two agents and live System Metrics. Switch the sidebar between icons and names with ⌥⌘B. The agents shown are demo scripts.*

**[Download Batty](https://batty.sstools.co)**. The same notarized DMG is attached to each [GitHub release](https://github.com/brennanMKE/Batty/releases).

## Get started

1. Download Batty, open the DMG and drag Batty to Applications.
2. Open Batty and run your agent in the first terminal, for example `claude` or `codex`.
3. Press ⌘D to split, ⌘T for a new Tab or ⌘N for a new Session, and start another.

## What it does

- **Sessions, Panes and Tabs.** Give each project a Session in the sidebar, split it into Panes and add Tabs to each Pane.
- **Bell Feed.** See which Tab rang or sent a notification while you were elsewhere, and click to go there.
- **Keep terminals running.** Terminals keep running when Batty quits, crashes or updates, and Batty reconnects to them when it opens again. On by default.
- **Remote Terminals (Preview).** Open terminals on another computer that runs [Belfry](https://belfry.sstools.co). Off until you turn it on in Settings. [How it works](https://batty.sstools.co/docs/remote-terminals.html).
- **Projects.** Save a Session's folder, layout, Tabs and startup commands, and open it again later.
- **Tools for agents.** With the optional `batty` command or MCP server, an agent can open Panes, run commands where you can watch and notify you. See the [Docs](https://batty.sstools.co/docs/).
- **Themes and shortcuts.** Choose from Ghostty's themes, and change the keyboard shortcuts in Settings.

[Privacy](https://batty.sstools.co/privacy.html) lists every network connection Batty makes.

## Requirements

- macOS 15.6 or later
- Apple Silicon or Intel Mac

## Building

```bash
./build.sh
open Batty.xcworkspace
```

`./build.sh` builds Batty Beta, which installs beside the release app. It runs `xcodebuild` with the right scheme and workspace; only `./build.sh release` builds the release app. In Xcode, open `Batty.xcworkspace`, not `Batty.xcodeproj`: the workspace includes the BattyKit package, so its tests appear in the Test Navigator.

## License

See [LICENSE](LICENSE).
