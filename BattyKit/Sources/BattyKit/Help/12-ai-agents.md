# AI Agents and Servers

Everything on this page is optional and stays off until you set it up; Batty works fine on its own. Coding agents such as Claude Code, Codex, Cursor and OpenCode, running in a terminal Pane, can drive Batty with the `batty` command-line tool or its MCP server. In Batty Beta the command is `batty-beta`.

## What an agent knows

Every terminal Pane sets `BATTY_SESSION_ID`, `BATTY_TAB_ID` and `BATTY_PANE_ID`, plus `BATTY_BUNDLE_ID`, which names the app that owns the Pane. In a Pane of the other app (Batty or Batty Beta), the CLI and MCP server ignore those ids and say which CLI drives that Pane. `batty agent context` prints which Session, Tab and Pane the agent is in, plus the rules for driving Batty; in a remote terminal it says so, and that `batty` there can't reach the user's Batty, so most commands are refused; elsewhere outside Batty it prints nothing. The MCP server's instructions name the same Pane, and a command or tool given no target acts on the caller's own Pane. For Claude Code, the plugin's SessionStart hook adds this note to every new session started in a Pane, so you don't need a Batty note in `CLAUDE.md`; other agents get the Pane and the key rules from the MCP server's instructions.

## Setting it up

Open **Settings → Advanced → Command Line and AI Agents**. There you can install the command-line tool (`/usr/local/bin/batty`), and the MCP server and agent guidance for each agent Batty detects: tick the agents, click **Install Selected…**, check the preview, then click **Install**. The MCP server works without the command-line tool.

`batty agent install` does the same from a shell; add `--dry-run` to preview it. Batty offers nothing at launch. After an app update it quietly refreshes only what you installed.

## What is written where

- **Claude Code** — a local plugin named `batty`, staged in `~/Library/Application Support/Batty/AgentPlugin/`, with the skill, the MCP server and a SessionStart hook that runs `batty agent context`. It is installed with `claude plugin`.
- **Codex** — the skill, and a marked block in `~/.codex/config.toml` that passes the four `BATTY_*` variables, and `BELFRY_TERMINAL_ID` and `BELFRY_HOST` so Batty's tools know they are in a remote terminal. The file is backed up first, and later installs replace only that block. If you installed it from a shell before Batty 1.6.5 on a Mac you open remote terminals on, run `batty agent install` there again.
- **Cursor** and **OpenCode** — the skill, and Batty's entry in `~/.cursor/mcp.json` or `opencode.json`. The file is backed up first and only Batty's key changes.
- The skill is also placed in `~/.agents/skills`.

## Instructions files (optional)

In **Agent Instructions (optional)**, **Add to Project…** adds a marked Batty section to a project's `AGENTS.md` or `CLAUDE.md` after showing a preview. **Copy Prompt** copies a prompt to give your agent; the agent then adds or updates a Batty section in its own global instructions file. Batty never edits those global files itself. Both sections also tell an agent in a remote terminal that it can't control the Batty on your Mac, except to get your attention with `batty notify`, and to use the server commands there only when you ask.

A section you already added doesn't change when Batty updates. If you added one before Batty 1.6.5 and use remote terminals, add it again with **Add to Project…** or **Copy Prompt**: the new section replaces the old one. Agents in a remote terminal read the files on the server, so do the same there: give the prompt to an agent on the server, and add the section to the project's folder there, or pull the changed file.

## Removing it

Click **Remove…** on an agent's row. Removed files move to `AgentGuidanceBackups` in Batty's Application Support folder. To remove a Batty section from a global instructions file, ask the agent or edit the file.

## What agents can do

- Open a status Pane: `batty pane split --view git-status --unique`.
- Run a command and get its exit status: `batty tab new -c "make test" --wait`, or `batty pane split -c "make test" --wait`.
- Run a command that needs your answer (a y/N prompt, `sudo`, a login) in a new Pane you can type into: `batty pane split -c "scripts/deploy.sh"`. The agent tells you which Pane and what to answer, then waits with `batty pane wait`, and never answers for you.
- Post to the Bell Feed: `batty notify --title "Tests passed"`.
- Set a Reminder: `batty session remind`.
- See what rang and go there: `batty bell list --unread`, `batty bell jump`.
- Close what they opened, by id: `batty pane close --pane <id>` and `batty session close --session <id>`.

Each command has a matching MCP tool. `batty capabilities` lists them all.

MCP tools load in groups. An agent starts with the core tools for Sessions, Tabs, Panes, `notify` and `bell_list`. Claude Code, which loads tool schemas only when it needs them, gets every tool at start. For other agents, the `batty_tools` tool loads the `servers`, `projects` and `bells` groups when it needs them (`enable`), or runs any tool by name (`call` with `arguments`) for an agent that doesn't see tools loaded later. Approving `batty_tools` approves the tools it calls. To list every tool at start for other agents, turn on **Load every MCP tool at start** in Settings → Advanced → Command Line and AI Agents, or run `batty mcp --all-tools`.

## Servers

`batty server start --port 3000 -- npm run dev` runs a dev server in a terminal Pane, and a Process Status Pane watches it. It runs in the current directory, or `--cwd <dir>`. If another program already uses the port, nothing is started and the command names that program. `batty server share --port 3000` lists a server that is already running; Batty never stops it, and `batty server unshare --port 3000` or **Remove from List** takes it off the list. `batty server list`, `batty server stop --port 3000` and `batty server restart --port 3000` do what they say. Stop also ends a server that isn't listening yet. Stopping a server, from the CLI or from **Stop** in the toolbar's Servers, closes the Process Status Pane Batty opened for it and keeps its terminal Pane with the last output, and so does unsharing it or its command exiting or crashing; `batty server stop --close-terminal` closes the terminal Tab too. `--name` also titles the server's terminal Tab. `batty server start`, `restart`, `serve` and `share` take `--wait`: they reply once the server listens (exit 0), its command exits non-zero first (exit 9), or it stops or is still starting at `--timeout` (exit 10). `batty server wait --name api` waits for a server another agent is starting, by name, port or id, even before it exists. `batty server list --json` says which Session each server is in and what it runs (`sessionID`, `command`, `cwd`, `startedAt`), and `--name` filters it.

The **Servers** toolbar button appears only while a server is listed, or always with **Settings → General → Servers → Always show Servers in the toolbar**. Each row has **Copy URL** and a menu with **Open in Browser**, **Show Terminal**, **Restart** and **Stop**.

## Serving a folder

`batty server serve ./site` serves a folder on 127.0.0.1. When PhotonHTTP's `photon` command is installed, `serve` runs `photon serve` in a terminal Pane; otherwise Batty's built-in server serves the folder and reloads open pages when a file changes. `--engine builtin` always uses the built-in server (for example to keep reloading); `--engine photon` uses `photon` and fails, before opening a Pane, when it isn't installed.

PhotonHTTP is optional. **Settings → General → Servers** shows whether it is installed, and **Install PhotonHTTP…** runs its installer in a new terminal Pane, only when you click it:

```
curl -fsSL https://photon-http.sstools.co/install.sh | bash
```

It builds PhotonHTTP from source (macOS 15 or later, Swift 6.4 toolchain) and installs `photon` to `/usr/local/bin`, which may ask for your administrator password in that Pane. Check it with `photon --help`. See https://photon-http.sstools.co/docs/getting-started.md.

To share a page: write the files into a project folder, run `batty server serve` on it, give the localhost URL from `batty server list`, share on the tailnet only if asked, and stop the server when done.

## Tailnet sharing

Sharing on your tailnet is opt-in for each server. **Share on Tailnet**, or `batty server tailnet --port 3000` (`--off` to stop), runs `tailscale serve` for that port. It is offered only while Tailscale is running; once shared, the row shows the tailnet address; copy it with the button beside it or **Copy Tailnet URL** in the "…" menu, or open it with **Open Tailnet URL in Browser**. Batty removes only mappings it made, including when it quits. A mapping that was already in place shows "Shared on Tailnet outside Batty" and is left alone.

## Viewing pages

Batty has no web view. An agent that needs to look at or test a page uses the webdriver you told it about, for example `safaridriver` (run `safaridriver --enable` once), against the URL from `batty server list`. Batty never starts a browser automation tool.

## More

`batty capabilities` lists every command and flag this build of Batty supports.
