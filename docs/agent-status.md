# Busy and Idle for agents in the Remote Terminals list

For agents that a program started in a remote terminal with
`belfry create --as-parent --label agent=<name>` (#1311). Batty lists them by that name.
Without anything on this page their row says **Running** and when they last printed. With it, it
says **Busy** or **Idle**.

> **Not tried yet with a running agent.** The hooks were checked against the Claude Code
> documentation on 2026-12-26, and their commands were run with a stand-in for `belfry`.

## What a program posts

Belfry keeps one status per terminal, with a schema name and a body that it never reads. The
terminal's own programs may post it: they have `BELFRY_TERMINAL_ID` and `BELFRY_STATUS_SECRET`.
Belfry 0.4.1 has all of this.

Schema `batty.agent/1`, body one JSON object of at most 1024 bytes:

```json
{"state": "busy", "at": "2026-12-25T18:04:05Z"}
```

| Key | Value |
|---|---|
| `state` | `busy`: it works on a turn. `idle`: it waits for its next instruction |
| `at` | UTC, exactly in this form, from the server's clock. With `busy`: now; needed. With `idle`: when the turn finished; leave it out if none did |

Batty ignores other keys. A change that breaks this gets `batty.agent/2`.

**A question for the user isn't a status.** That is `belfry attention`, and it wins: the row then
says what the agent asks and comes first in its section.

## What the row says

| Row | When |
|---|---|
| Busy · last output 2 minutes ago | Posted at most an hour before the last output, and that is less than ten minutes old |
| Idle · finished 12 minutes ago | With `at`. If the terminal printed a minute or more later, its last output follows |
| Idle · last output 12 minutes ago | Without `at` |
| Running · last output 12 minutes ago | Everything else: no status, another schema, not this form, too long, a time that can't be right, or a busy that is too old |

- **An agent that crashed isn't busy for long.** If nothing prints any more, Busy goes after ten
  minutes. If it left a shell that prints, Busy goes an hour after the agent's last post. So post
  `busy` again while it works; the hooks below do it after each tool. A single tool that runs for
  over an hour reads Running until it ends.
- **An agent that waits for the user and doesn't say so** reads Busy, by the same two rules: for ten
  minutes if its question stands still, for an hour if its terminal goes on printing. The hooks below
  post the questions that Claude Code tells them about.
- **Idle doesn't run out.** An agent that was killed while idle, and left a shell, reads Idle until it
  posts again or the terminal ends. The time of its last output stands beside it. Start the agent with
  `-lic '<command>'`, as below, and the terminal ends with it.
- **A server's restart** that keeps its terminals keeps the status too, and the same rules hold.
- **Clocks may differ.** The two times from the server are compared with each other. Only the ten minutes
  use the Mac's clock: if it is wrong by more than that, a working agent reads Running.
- **No text of the program's is shown,** only the words Busy and Idle. The row's tooltip says that
  the agent reports them.
- **How soon it shows:** a server with Belfry 0.4.5 sends its list when something changed, at most every
  2 seconds while the list is open and every 10 while it is closed. An older one is asked every 15
  seconds, and once a minute while the list is closed. A status causes no request of its own, but each
  new one makes the server send its list again.

## Typing into an agent

`belfry send` takes control: a Tab that controls the terminal then only observes. So a coordinator
that types into an agent by itself should ask first whether somebody is there, with one option:

```
belfry send <id> 'go on' --enter --if-uncontrolled
```

It types only if no other client controls the terminal. A Tab that only observes doesn't count.

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | It was typed | |
| 5 | Nothing was typed: somebody else is in control. With `--json`, `controlledBy` says who, unless they have just left | Wait, or ask the user |
| 1 or 4 | It failed or ran out of time. If that was while typing, part of the text may be there | Look with `belfry output <id>` before sending again |

- **It is checked once,** when the command connects. Whoever takes control after that gets it.
- **Somebody whose Mac hangs or lost the network** keeps control for about 30 seconds. Until then it
  is exit 5.
- **It needs Belfry 0.4.5** on the server, where the coordinator runs. An older `belfry` doesn't know the
  option and types nothing.

## Claude Code

[`claude-code-agent-hooks.json`](claude-code-agent-hooks.json) is a settings file. Give it to one run:

```
belfry create --as-parent --cwd <project> --label agent=<name> \
  -- /bin/zsh -lic 'claude --settings "<full path>/claude-code-agent-hooks.json"'
```

| Hook | Matcher | Posts |
|---|---|---|
| `SessionStart` | `startup\|resume\|clear\|fork` | attention `none`, `idle` without a time |
| `UserPromptSubmit` | | attention `none`, `busy` |
| `PreToolUse` | `AskUserQuestion` | attention `question`: "asks a question" |
| `PreToolUse` | `ExitPlanMode` | attention `approval`: "has a plan to approve" |
| `Notification` | `permission_prompt` | attention `approval`: "wants to use a tool" |
| `Notification` | `elicitation_dialog\|elicitation_url_dialog` | attention `question`: "a tool asks for input" |
| `PostToolUse`, `PostToolUseFailure` | | attention `none`, `busy` |
| `Stop` | | attention `none`, `idle` with the time |
| `StopFailure`, `Interrupt` | | attention `none`, `idle` without a time: the turn didn't finish |
| `SessionEnd` | `logout\|prompt_input_exit\|other` | attention `none`, no status |

"Attention `none`" takes back only the four questions above, except after a prompt and at the end of the
session, where it takes back any. So a question that the agent asks itself, with `belfry attention` in a
command, stays until the next prompt.

The commands, for `busy` (`idle` without a time has only `{"state":"idle"}`):

```
belfry info | grep -Eq '^attention: <one of the four>$' && belfry attention --level none
printf '{"state":"busy","at":"%s"}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  | belfry status --schema batty.agent/1 --set -
```

`belfry status --clear` takes the status away. Each hook does nothing outside a Belfry terminal, prints
nothing (what some hooks print becomes context for the agent), always succeeds, and is stopped
after 5 seconds, or 2 after a tool. So a failing `belfry` never stops the agent, and never tells you
either. A server that hangs costs up to 2 seconds for each tool. The hooks don't run in the background
(`async`), since a late `busy` could then land after the `idle` of the same turn.

### Why these

- **`SessionStart` leaves out `compact`:** the documentation doesn't say that it stays out of a running
  turn, and it would say idle there.
- **`UserPromptSubmit` also fires** when a background subagent reports back or another session
  sends a message, so such a turn reads Busy too.
- **`Stop` doesn't fire** on Esc (`Interrupt`) or an API error (`StopFailure`).
- **No attention for `idle_prompt`:** an idle agent waits for its coordinator, not for the user.

### Check first

1. **Use the file as it is.** Start one agent, give it a prompt, then ask from the coordinator:
   `belfry status <id>`. It prints `batty.agent/1` and the body. If it says that no status is set, the
   hooks don't reach Belfry; go on with 2 and 5.
2. **The secret should be there.** The documentation says that a hook inherits Claude Code's
   environment. Variables that look like credentials, by name or value, are taken away with
   `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`; it names no other case. `BELFRY_STATUS_SECRET` probably
   looks like one, so leave that setting out for these agents. If it must be set: create the agent with
   `--secrets-file <new file>` and add `--secret-file <that file>` to each `belfry attention` and
   `belfry status` in a copy of the hooks for that agent. That file also holds the control secret; keep it
   out of the project.
3. **`Interrupt` needs Claude Code 2.1.335.** An older one may warn about it at the start. Take
   the block out there; after Esc the row then reads Busy until nothing was printed for ten minutes.
4. The documentation says that hooks of the settings levels add up, but doesn't name `--settings`. See
   if your own hooks still run. With `disableAllHooks` in the settings none runs.
5. Is `belfry` in the `PATH` of the hooks? With Belfry Beta the command is `belfry-beta`.

### Limits

- **A background subagent** runs the same hooks for its tools. While it works, the row reads Busy
  although the main turn has ended, and its next finished tool clears a question that the main turn
  still asks. A background command doesn't count: the row reads Idle.
- **Tools that run at the same time:** one that finishes takes back the question for another that still
  waits for permission.
- **If the user refuses a tool,** no hook says so. The question stays until the agent uses its next
  tool or the turn ends.
- `permission_prompt` comes after about six seconds without a key, so an answer within that time shows
  nothing.
