# Giving AI agents Batty context and tools from the start

Status: plan, 2026-12-08. Written with input from the Agora session; Belfry writes a companion doc
for its own CLI. Nothing here is built yet except what "What Batty has today" lists.

## Summary

An agent can drive Batty in two ways: through the `batty mcp` server, or through the `batty` CLI
called from its shell tool. The CLI route costs almost no context. A short note in the system
prompt says the CLI exists and how to ask it for help; the agent then runs `batty capabilities`
and `batty help <verb>` only when it needs a verb. That's "MCP without MCP": the CLI on `PATH`, plus
the `BATTY_*` env vars every Pane already sets, is the whole integration.

Measured on Batty 1.5.0, from a Pane:

| Way in | What enters the context | Size |
|---|---|---|
| `batty mcp`, every tool (what Claude Code gets) | 47 tool schemas | 40,596 characters, about 10k tokens, in every request (cached, but it fills the window) |
| `batty mcp` instructions | Pane ids and rules | 1,784 characters |
| `batty agent context` (SessionStart hook) | Pane ids and rules | about 1,800 characters, once |
| `batty capabilities` | one line per verb | 6,320 characters, only when the agent runs it |
| `batty help pane split` | one verb's flags | 54 lines, only when the agent runs it |

So the CLI route loads about 2% of what MCP loads when every schema is loaded up front. That is
the worst case: recent Claude Code can defer MCP tool schemas behind its tool search and load them
on demand, so measure with tool search on before using the figure to set a default. For kolo runs
the question doesn't arise, since MCP isn't loaded there at all (see "Agents launched by kolo").
In either case the CLI pays for detail only when it's used. What
it costs instead: the agent has to learn the CLI from the note and from `--help`, so the help text
must be complete and terse, and guards an MCP proxy would apply don't see shell calls (see
"Permissions").

This fits the top design goal: all of it is opt-in through `batty agent install` and Settings →
Advanced → AI Agents, and nothing is added to a session the user didn't set up.

## What Batty has today (1.5.0)

- **`batty agent context [--json]`** prints the Session, Tab and Pane the caller is in, plus the
  rules for driving Batty. Outside Batty it prints nothing and exits 0.
- **`batty agent install`** installs, per tool:
  - Claude Code: a local plugin (`batty` or `batty-beta`) with the skill, the MCP server and a
    `SessionStart` hook that runs `agent context`.
  - Codex: the skill and a marked `[mcp_servers.<key>]` block in `config.toml` that forwards the
    `BATTY_*` vars.
  - Cursor and OpenCode: the skill and an MCP entry.
  - `~/.agents/skills` always; `--project DIR` adds a marked section to the project's `AGENTS.md`.
- **`batty mcp`** generates its tools from `batty capabilities --json`, so the MCP tools and the CLI
  can't drift. Claude Code gets every tool; other clients get a core set and load the rest in
  groups with `batty_tools`.
- **Help:** every verb has `--help`, and `batty help <verb> [<sub>]` prints the same text.
- **Global guidance:** a prompt in `docs/batty-cli-agent-workflows.md` has the agent add a
  `## Batty` section to its own global instructions file. Batty never writes those files itself.

## Ways to give an agent context at start

### Claude Code

| Way in | When it applies | Good for |
|---|---|---|
| `CLAUDE.md` / `AGENTS.md` in the working folder | every session there | project rules; `--project` writes Batty's section |
| `~/.claude/CLAUDE.md` | every session | the global `## Batty` section |
| `--add-dir <dir>` | one run | a context folder whose `CLAUDE.md` is loaded, without touching the repo |
| `--append-system-prompt` / `--system-prompt[-file]` | one run | a launcher's note (kolo already uses this) |
| `--settings <file-or-json>` | one run, added to the user's settings | hooks, permissions and env for a run, without editing the user's files |
| `SessionStart` hook | session start | fresh state: `batty agent context` output; can set env for later shell calls by writing to `CLAUDE_ENV_FILE` |
| `UserPromptSubmit` hook | every turn | state that changes between turns; use sparingly, it costs every turn |
| `--plugin-dir <dir or zip>` | one run | one bundle of skills, commands, hooks and MCP servers (kolo already uses this) |
| `--agents <json>` | one run | subagents defined inline |
| env from the parent process | every shell call | `BATTY_*` today; the target ids the CLI resolves |
| `--input-format stream-json` | a running `claude -p` | feeding messages into a long-lived process: the Belfry `pipe` kind |

### Codex

- `AGENTS.md` in the working folder, and the global `~/.codex/AGENTS.md`.
- `~/.codex/config.toml`, layered per run with `-p <profile>` (`$CODEX_HOME/<name>.config.toml`)
  or overridden per key with `-c key=value`.
- `[mcp_servers]` with `env_vars` to forward `BATTY_*`, `BELFRY_TERMINAL_ID` and `BELFRY_HOST`; `agent install` writes this today.
- `-c developer_instructions="..."` carries the note for one run, the way
  `--append-system-prompt` does.
- Codex scrubs env from its shell by default, so `BATTY_*` reach the agent's shell calls only with
  `-c shell_environment_policy.inherit=all` (or a `set` table). Without them the CLI can't tell
  which Pane it's in.
- Codex's sandbox must allow the CLI to reach Batty's broker (an XPC Mach service, see
  "Sandboxes"), or `batty` calls fail under it; untested.
- kolo also turns off the user's own MCP servers per run with
  `-c mcp_servers.<name>.enabled=false`.
- `codex exec --json` for headless runs.

### OpenCode

- `AGENTS.md` in the working folder, and `~/.config/opencode/AGENTS.md`.
- `opencode.json`: an MCP entry (`agent install` writes it today), plus `instructions` to load more
  files. `--agent` picks an agent with its own prompt.
- Per run, without editing the user's `opencode.json`: `OPENCODE_CONFIG` (a file),
  `OPENCODE_CONFIG_CONTENT` (inline JSON) or `OPENCODE_CONFIG_DIR`, whose `instructions` can name
  the note's file. `OPENCODE_PERMISSION` can allow `batty *` in bash for the run.

kolo writes its prompt to a file and passes `"instructions": ["<file>"]` in
`OPENCODE_CONFIG_CONTENT`, dropping any inherited value first.

The Codex and OpenCode details come from kolo (Agora's `internal/kolo/runner`, which uses
`developer_instructions` and `OPENCODE_CONFIG_CONTENT` today) and Belfry's `docs/agent-cli.md`
(568f74b).

## The CLI used like an MCP server

### The note

A launcher or hook gives the agent one short block, and nothing else:

```text
Batty CLI: `batty` (or `batty-beta` when BATTY_BUNDLE_ID is co.sstools.Batty.beta) controls the
Batty terminal app. Run `batty capabilities` for the verbs, `batty help <verb> [<sub>]` for one
verb's flags. Commands given no --session/--pane act on your own Pane. Add --json for
machine-readable output; exit codes are listed by `batty capabilities`.
```

`batty agent context` already carries most of this. Plan: add `batty agent context --cli`, which
prints this note plus the Pane ids, and points only at the CLI, for runs that don't load the MCP
server. The SessionStart hook keeps printing the current text unless the user picks the CLI-only
mode in Settings → Advanced → AI Agents.

### What the help text has to do

The note is only as good as the help it points to. Each of these becomes a check in the
capabilities tests:

1. Every flag of every verb appears in `batty help <verb>`, with its default and its values.
2. Every verb's help ends with one or two runnable examples.
3. `batty capabilities` stays one line per verb (it's what the agent reads first), and states the
   exit-code vocabulary once.
4. `--json` output is documented per verb, so the agent knows which field holds the new id.
5. Errors name the fix ("no Pane with that id; run `batty list panes`"), since there is no schema
   to catch a bad argument before the call.

### Permissions

A guard in an MCP proxy (allow `pane_split`, deny `session_close`) doesn't see a shell call, so
anything that matters must be enforced by the CLI itself, or by Batty behind it:

- **Scope:** an optional `BATTY_SCOPE` env var a launcher sets (`pane`, `session`, or unset for
  everything). With `session`, verbs that target another Session refuse with a clear error.
- **Read-only:** `BATTY_SCOPE=observe` allows only verbs that change nothing.
- **Names:** Batty keeps the `BATTY_` prefix (`BATTY_SESSION_ID`, `BATTY_TAB_ID`, `BATTY_PANE_ID`,
  `BATTY_BUNDLE_ID`, and `BATTY_SCOPE` if built). Belfry's are `BELFRY_SOCKET`,
  `BELFRY_TERMINAL_ID` and `BELFRY_STATUS_SECRET`; a pipe agent may have both sets, and neither
  CLI reads the other's.
- **What this protects:** the CLI and Batty run as the same macOS user as the agent, so a
  determined process can unset the var. Scope stops mistakes, such as an agent closing the user's
  other Sessions; it isn't a security boundary. The same limit applies to Belfry's
  `controller: creatorOnly` for a `.local` creator.
- **Later, a real boundary:** Belfry's `create` returns a control secret and a status secret, and
  kolo gives the agent only the status secret, so the server enforces access. Batty could do the
  same (a per-run token the broker checks) once scope matters for remote agents.
- Claude Code's own permission rules (`Bash(batty session close:*)`) still apply to shell calls,
  and `--settings` can set them per run.

## Agents launched by kolo

From Agora's review of kolo's runner (`command.go`, `env.go`, `sandbox.go`):

- **No MCP, no plugin, no hook.** Claude runs use `--strict-mcp-config`; chat and workspace runs
  use `--restricted`, which ignores user settings and plugins; Codex runs turn off the user's MCP
  servers. So `batty mcp`, the Batty plugin and its `SessionStart` hook never load in a kolo run.
  The note, passed by `--append-system-prompt`, `developer_instructions` or `instructions`, is the
  only route.
- **Env by allow-list.** kolo passes env from a base list plus per-runtime prefixes, so no
  `BATTY_*` reaches a run unless kolo adds it. `BATTY_SCOPE` or a target id would be set by kolo on
  the invocation: a kolo change, not inheritance. `PATH` is passed, so `batty` is found when it's
  on the owner's `PATH`.
- **Chat runs have no shell.** Chat-access Claude runs get Read, Write, Edit, Glob, Grep and Skill
  only, so they can't call any CLI. Only workspace and full runs can.

### Sandboxes

Workspace runs are in Seatbelt. With kolo's allow-list proxy on, the profile has
`(deny network-outbound)` with only localhost IP allowed, and it also denies Claude Code's
`cc-socks` folders.

The `batty` CLI doesn't use a socket file: it reaches the app through the broker's XPC Mach
service, `co.sstools.Batty.broker` (`co.sstools.Batty.beta.broker` for Beta, from
`ServiceNames.broker(for:)`). In Seatbelt that is a `mach-lookup` permission, not a network or file
one. It works in kolo's jail today: the profile is `(allow default)` with no mach-lookup deny, and
`batty ping` under the same network and `cc-socks` denies reported the broker reachable, exit 0
(Agora, 2026-12-08). A future kolo issue could add a test that keeps both broker names reachable in case the
profile ever moves to deny-default, which would then need
`(allow mach-lookup (global-name "co.sstools.Batty.broker"))` and the Beta name. Belfry's Unix socket needs its own file and `network-outbound` allow
for its path, kept out of `cc-socks`.

## Agents that aren't in a Pane

Agora's long-lived agents run as Belfry `pipe` processes with no Pane, so no `BATTY_PANE_ID` is set
(see `agent-ptys-agora-belfry.md`). They still need to present a Pane when a person is needed:

- The agent's own handle is Belfry's: `belfry attention --level question --reason "..."`, using
  `BELFRY_TERMINAL_ID` and `BELFRY_STATUS_SECRET`, asks a person in (Belfry `docs/agent-cli.md`).
- kolo passes the note with `--append-system-prompt`, or through a `--settings` `SessionStart`
  hook, at spawn.
- With no Pane, a verb given no target refuses rather than guessing, and the note says to name a
  Session or to use `batty new`.
- Showing a Pane for a pipe goes through kolo's takeover CLI and the `attention` field, not the
  agent calling `batty pane split` itself. That keeps "Panes only when a person is needed" in one
  place.

## Plan

1. **Measure and document** (docs only): add this comparison and the per-tool ways in to
   `docs/batty-cli-agent-workflows.md` under "Installing the guidance".
2. **Help audit:** a test that walks `capabilities --json` and fails when a flag is missing from a
   verb's help or a verb has no example; fix the gaps it finds.
3. **`batty agent context --cli`**, plus a CLI-only choice in Settings → Advanced → AI Agents that
   makes the installed hook print it, and leaves the MCP server out of the plugin.
4. **`BATTY_SCOPE`** in the CLI, refused verbs listed in `capabilities`.
5. **Launcher recipe** for kolo and similar tools: `--append-system-prompt "$(batty agent context
   --cli)"` for Claude Code, and the matching recipes for Codex (`-c developer_instructions`, env
   inheritance, sandbox socket access) and OpenCode (`OPENCODE_CONFIG_CONTENT`).

These are options for planning only. Nothing is scheduled; items would become issues only if you choose to build them.

## Decisions

1. Keep MCP as the default `agent install` choice and offer CLI-only as an option, or make
   CLI-only the default for Claude Code? *(Recommended: keep MCP the default for 1.6.0, measure
   with Claude Code's tool search on, decide for 2.0. kolo uses the CLI note regardless.)*
2. `BATTY_SCOPE` in 1.6.0 or later? *(Recommended: with the Belfry preview, since remote agents
   make scope matter more.)*
3. Should Belfry's CLI follow the same note-plus-help pattern? *(Recommended: yes. Belfry's `docs/agent-cli.md`
   already has matching `capabilities`, `help <verb>`, `--json` and fixed exit codes, so one note
   can name both CLIs.)*
