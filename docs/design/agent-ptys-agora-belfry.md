# Long-lived agent processes in Belfry, driven by Agora, shown in Batty on demand

Status: proposal, 2026-12-08; reviewed by Agora and Belfry (corrections applied). Written from a discussion between the Batty session (batty-c4)
and the Agora session (agora-a4), with the Belfry session (belfry-69) contributing its early stance on labels, input acks and state. Agora's runner
is `kolo` (`internal/kolo/runner/`). Belfry is at https://github.com/brennanMKE/Belfry (`b918880`).

User goal, 2026-12-08: AI coding tools (Claude Code, Codex, OpenCode) run in PTYs that Belfry
hosts, and Agora talks to them even when nobody is viewing them in Batty, instead of starting new
context windows. Batty shows a Pane for such a process only when a person is needed, so screen
space goes where it matters. Belfry integrates with Batty first and should also serve Agora well.

## Findings first

1. **A long-lived process doesn't save tokens; a smaller context does.** Agora's measurements on
   the AgoraPlayground run (19 issues):

   | Setup | Tokens | Time |
   |---|---|---|
   | One Claude Code session | 14.05M | 26.5 min |
   | Agora with kolo runners | 47.37M (3.4×) | 49 min 49 s |

   - **Tokens are mostly cache reads:** every model turn re-sends the whole context.
   - **The biggest cost was the opposite of new contexts:** the lead agent resumed one growing
     session on each of its 20 wakes, re-reading about 1.2M tokens each time. That was 59% of
     all tokens. Agora #0160 now caps resume at 100k tokens of context.
   - **Coders started fresh per task at about 1M tokens each,** mostly orientation: re-reading
     AGENTS.md, the issue and the code.

   A process kept alive sends the same full context per turn as `--resume`, and the prompt cache
   is warm either way within its TTL. **The token levers are Agora's:** cap context, compact,
   batch related issues into one task, and give coders a shorter orientation. They don't depend
   on Belfry.
2. **What Belfry adds is real, but different:**
   - no start-up latency per message;
   - a process a person can open, watch and take over;
   - a Pane only when a person is needed;
   - processes that survive Batty quitting and updating (BattyHost's exec hand-off, #0716).
3. **Belfry stays generic.** It hosts processes and carries metadata. It doesn't infer agent
   state from the screen, OSC or hooks. kolo already gets everything from the tools' structured
   streams, and keeps the agent logic.

## How kolo runs agents today

- **One run per trigger:** a mention, an assignment, a task status change, a schedule. Each run
  is a fresh CLI process that exits at the end:
  - `claude -p … --output-format stream-json --verbose [--resume <session>]`, with kolo's per-run
    MCP config and permission flags per the agent's access: `--permission-mode dontAsk` with an
    allow-list for chat and workspace access, `--dangerously-skip-permissions` for full access;
  - `codex exec [resume] --json`;
  - `opencode run --format json`.
- **Context is kept by resuming the tool's own session id,** which kolo stores per agent and room
  or task. It starts fresh past 20 turns, 200k characters or (since #0160) 100k tokens of context, or when the task changes.
- **`kolo runner` is a launchd job on the owner's Mac,** running as that user, 3 runs at once by
  default. Each run gets:
  - a Seatbelt sandbox, built per run (working directory, a per-run files folder, deny paths)
    and passed inline as `sandbox-exec -p <profile> <tool> …`, for chat and workspace access;
  - an allow-list HTTPS proxy, for chat and workspace access;
  - a scrubbed environment (all access levels; full-access runs have no sandbox or proxy);
  - a per-run Agora token;
  - a local MCP server.
- **Signals all come from the structured stream:** steps, tool calls, per-turn usage, the final
  result, and a stall watchdog that counts output and tool calls, not wall time. Agents also call
  `report_progress`, which renews the run's lease. At chat and workspace access permission prompts never appear: the sandbox and the allow-list
  decide. At full access nothing is enforced.

## Design

### Run the tools headless, in a process Belfry hosts

The long-lived process is the tool's own streaming mode, not an interactive TUI with typed
keystrokes:

- `claude -p --input-format stream-json --output-format stream-json`;
- Codex app-server;
- `opencode serve`.

Each prompt is one JSON line, and idle, the result and usage arrive as events. Nothing is screen
scraped, and nothing types into a TUI that a program is also typing into.

**Belfry gets a second kind of hosted process, `pipe`, next to `terminal`:**

- spawned with stdin, stdout and stderr pipes instead of a PTY; `TerminalInfo` gains
  `kind: terminal | pipe` (default `terminal`), so `pipe` is an additive v1 kind;
- frames are reused, not multiplied:
  - the same `input(seq, Data)` and `inputAck(seq)` as terminals;
  - `output(Data)` carries a stream tag (stdout or stderr) for pipes only;
  - a new `closeInput`, for EOF on stdin, which headless CLIs may need;
  - `exited(code, runtimeMilliseconds)` as for terminals;
- replay is **one ring of tagged chunks**, so the order of stdout and stderr survives. The ring
  can cut a JSON line, so a consumer that attaches late resyncs at the first newline after
  `replayEnd`.

kolo is the controller and parses stdout. Observers, such as a Batty Pane, see the output as
text. To show steps rather than raw JSON, **kolo publishes a readable rendering**, for example to
a companion `terminal` it writes to. The rendering stays in kolo, so Belfry never parses agent
output.

### Taking over, and handing back

The tool's session file is the shared state, so a handoff is clean:

1. kolo sets `attention` on the process (below). Batty opens a Pane.
2. The person clicks **Take over** in that Pane. Batty runs kolo's CLI, `kolo runner takeover
   --label agora.task=<id>` (or `--run <id>`), which talks to a new control socket for `kolo
   runner` in kolo's state folder (0700, peer uid checked). The CLI exits 0 once the pipe has
   ended and the terminal exists, and prints the terminal's id. Belfry isn't involved in the
   request, and Batty doesn't depend on kolo's socket protocol. Answering in the Agora thread
   stays a second path; it doesn't need Batty to hold an Agora key. kolo stops the headless process at a turn
   boundary and creates a `terminal` running
   `claude --resume <session>` (or the Codex or OpenCode equivalent), interactive, with the same
   sandbox wrapper. The terminal carries the same labels, and Batty swaps the Pane onto it.
3. The person works. Exiting the interactive CLI is enough: kolo resumes headless by itself.
   **Hand back** (`kolo runner handback …`) is only for leaving the terminal open. kolo sees the terminal exit, clears `attention` and resumes headless
   with the same session id. All Belfry sees is kolo ending a pipe and creating a terminal with
   the same labels.
4. Agora's task status stays the source of truth. A person can instead answer in the Agora
   thread, and kolo resumes without any Pane.

### What Belfry adds, all generic

| Addition | Purpose | Where |
|---|---|---|
| **Exact spawn:** argv, env and cwd exactly as given, with no added environment; kolo's `sandbox-exec -p <profile>` wrapper is argv[0..2] and must survive verbatim, profile included. The local create body may be up to 1 MiB (macOS ARG_MAX for argv plus env); anything larger is refused, never truncated. `TerminalInfo.command` for a local spawn is a display string the creator supplies (kolo passes e.g. `claude`), never the argv, so observers don't see the profile or its paths. Belfry never logs argv or env | keeps kolo's Seatbelt, proxy and env scrub | local tier (Unix socket, same user) |
| **Secrets:** env is never in `TerminalInfo`, metadata, logs or anything an observer receives. argv is visible (`TerminalInfo.command`, `ps`), so kolo keeps tokens in env, never argv. Pipe output can include file contents and secrets, so remote devices don't observe `.local` creator processes by default: they're treated like the server's local Tabs (the `observeLocal` opt-in). Logs never include env, input or output bytes | the env holds a per-run Agora token; tool output is sensitive | both tiers |
| **Labels:** string key/value pairs set at create (`agora.run_id`, `agora.agent`, `agora.room`, `agora.task`, `runtime`), updatable on the local tier only (kolo may move `agora.task`). Keys `[a-z0-9._-]` up to 64 bytes, values up to 256 bytes, at most 32. Query: `GET /v1/terminals?label=agora.task=123`, repeated for AND | kolo and Batty find their processes | set and read in public v1; update on the local tier |
| **`creator`, replacing `owner`:** `.local(client)`, self-declared on the local tier (`batty`, `kolo`; same-uid trust, so a label, not a credential), or `.device(name, keyHash)` from the TLS pin. `restoreComplete` becomes generic: it reaps only unclaimed processes whose creator is the caller's own local client name | Batty's restore can never reap kolo's processes, and Belfry has no Batty special case. When this was written it reaped unclaimed terminals with owner nil, which would have killed kolo's processes on every Batty relaunch; since #1099 BattyHost ends no running terminal for being unclaimed, but Batty claims and shows every one, kolo's too | public v1 field; set on the local tier |
| **`attention {level, reason}`:** level `none`, `question`, `approval` or `review`, plus a one-line reason. A first-class field Batty understands, posted only on the local tier (never by a stream frame), and streamed in a `status` frame next to the opaque blob below | asks a person in; Batty reacts | post on the local tier; read in public v1 |
| **`pipe` kind**, as above. For terminals too: an `input` frame with a client sequence number, answered by `inputAck(seq)` once the bytes are written to the PTY master or pipe. It acknowledges the write, not the agent acting on it | headless agents without a PTY; reliable prompt delivery | public v1 + local |
| **Opaque `status`** (Belfry's proposal): a schema-versioned blob that a local process posts for a process, relayed as a `status` frame and a field on `TerminalInfo`, defined by Agora and Batty, never parsed by Belfry. Posting sits in the local tier only, because anything in that shell could post | agent state (idle, working, waiting) without Belfry reading screens | local tier to post, public v1 to read |
| **Signals:** kill with a signal (interrupt as SIGINT, stop as SIGTERM) | interrupts and stops | local tier (built in the design) |

Not added: agent-state inference, or any Claude, Codex or OpenCode specifics. Agora and Belfry agree there is no screen or OSC parsing. They differ slightly on hooks:

- **Agora:** no hook relay inside Belfry; kolo may install Claude Code hooks (Stop, Notification) itself.
- **Belfry:** hooks may post state, but only to the opaque `status` above, on the local tier.

The two fit together: kolo is the local process that posts state, from its stream or from hooks it installs. `attention` is the first-class field Batty understands; the opaque `status` blob next to it carries anything else Agora defines.

### Batty's side

- **Hidden by default.** Agent processes don't open Panes. They are listed in the Terminals view,
  grouped by labels (Agora room and task), with Observe, Take over and End.
- **Attention brings a Pane in,** behind a Settings opt-in ("Show agent terminals when they need
  me", off by default). That fits AGENTS.md's progressive disclosure: the feature reports on work
  the user started, and only after they turn it on. Batty then:
  - opens an observer Pane in a designated place: the Session linked to the Agora room's Project,
    or a Session named after the room;
  - rings the bell, so a Bell Feed row appears;
  - shows the reason in the Pane;
  - offers Take over.
  When `attention` returns to `none`, the Pane can close itself, which only detaches. A Pane the
  user opened stays.
- **Ending a process from Batty** is allowed; kolo treats it as a stop.
- Agents inside these processes get no `BATTY_*` variables unless kolo adds them. Batty's CLI
  and MCP keep their own authorization.

### Addressing and auth

kolo runs on the same Mac, as the same user, so it uses Belfry's **local tier** on the Unix socket
(a 0700 folder, peer uid checked). No pairing or mutual TLS is needed, and kolo, written in Go,
speaks HTTP and WebSocket over a Unix socket with the standard library. Remote runners later
would be paired devices, out of scope for now.

### Who may control what

- **A kolo pipe has exactly one writer: kolo.** Two writers on a stream-json stdin would corrupt
  it. A spawn option `controller: creatorOnly` means only the creator may attach as controller;
  every other client, Batty included, is an observer. What it protects depends on the creator:
  - for a `.local` creator the name is self-declared over a same-uid socket, so it stops mistakes
    (Batty sending keystrokes into kolo's stdin), not a hostile process running as the same user;
  - for a `.device` creator it's enforced by the TLS pin.
- **A takeover terminal is the reverse:** the person's Batty Pane controls it, and kolo only
  observes.
- **Re-adopting after a reload needs no new flag.** `kolo update` and drains start a new worker
  while the old one finishes its runs. The new worker lists its processes by label and
  `creator`, attaches as controller, and resyncs at the first newline after `replayEnd`. With
  `creatorOnly`, a controller attach by the creator always takes control: the current
  controller, alive, dead or draining, is demoted with `role(observer)` and the old worker
  exits. The server pings streams and drops any that miss pongs for about 30 s, so dead
  controllers don't linger in `TerminalInfo`. That is server housekeeping, not protocol.

### Order relative to the v1 freeze

Input acks, labels, `creator` and `attention`/`status`, plus `kind` on `TerminalInfo`, are cheap,
protocol-shaped, and go into Belfry **before protocol v1 freezes**, even though the `pipe` kind
and the local tier arrive after Batty 1.6.0. Otherwise v1 freezes without them.

### Lifecycle

- **Concurrency** stays kolo's: 3 runs by default. A warm, idle headless process holds no run
  slot but costs memory.
- **Idle expiry:** kolo ends an idle process after about 15 to 60 minutes, about the prompt cache
  TTL. Nothing is lost: the next run resumes the session id.
- **Who ends them:** kolo ends what it created; a person may end any in Batty.
- **Usage, cost and steps** keep flowing from the stream to Agora's progress and finish endpoints,
  as today. Logs stay in kolo's state folder.
- **Updates:** BattyHost's exec hand-off keeps these processes across a Batty update. kolo's own
  update drains: old workers finish their runs, new ones take new runs.

### The gap: per-run state is fixed when a long-lived process starts

Today a run's rights are set when its process starts and end with it. A process that serves
many runs breaks that unless kolo changes how runs are scoped:

- **Token and MCP.** The per-run Agora token, its lease, and the local MCP endpoint
  (127.0.0.1, bearer = run token) live and die with one run. A long-lived process needs a stable
  endpoint, and kolo re-binds it to the current run's token and lease behind it.
- **Tools depend on who woke the run.**
  - Connected services such as MailBroker are offered only in runs the owner started.
  - A run woken by someone else gets fewer rights.
  - A process's tool list is fixed when it starts, so kolo must decide at each call from the
    current run, or keep separate processes per (agent, room or task, owner-started or not).
- **Untrusted content (Agora #0138).** Once a run reads mail or another connected service, its
  network and outward tools are narrowed. In a long-lived process that content stays in the
  context, so the narrowing must last until the process ends, not reset per run. That's another
  reason to end processes on idle or on task change.
- **Sandbox paths.** The working directory, the files folder and the profile are fixed when the
  process starts. So the natural unit is one process per (agent, task) or (agent, room), which is
  also how kolo keys its session state.

## What to copy from kolo

- **A claim with a lease** that progress renews: a model for idle expiry and stuck-process
  handling.
- **One controller at a time,** which Belfry already has.
- **A stall watchdog** that counts output and tool calls, not wall time.
- **An env scrub and a per-process token** scoped to one run.
- **Draining on update.**

## Prototype before committing

1. Does `claude -p --input-format stream-json` handle interrupts mid-turn, and resuming, as
   cleanly as separate `-p` runs? The same check for Codex app-server and `opencode serve`.
   Agora's open question; do this first.
2. Takeover round trip: stop headless, run `claude --resume` interactive, exit, resume headless,
   with nothing lost in the session file.
3. kolo's Seatbelt wrapper, with its inline per-run profile, spawned through Belfry: the sandbox,
   the proxy and the scrubbed env are unchanged.
4. Memory of N warm idle headless processes, to choose the idle-expiry default.
5. A stable per-process MCP endpoint that re-binds to each run's token and lease, with tool
   gating that follows the current run (owner-started or not, narrowed after untrusted content).

## Dependencies and timing

- Needs Belfry's **local tier**, which needs PhotonHTTP's Unix-socket listener (about 2 to 4
  days, in PhotonHTTP's estimate), and the `pipe` kind, labels, creator and `attention`. That puts
  it **after Batty 1.6.0's critical path:** 1.6.x at the earliest, or with Belfry standalone in
  2.0.
- The token savings don't wait for any of this. Agora's #0160 cap, batching issues into one task
  and shorter orientation are where the 3.4× goes.

## Decisions needed

1. **Headless streaming modes, not keystrokes typed into TUIs,** with a `pipe` kind in Belfry.
   *(Recommended by both Agora and Batty.)*
2. **Belfry stays agent-agnostic:** labels, `creator` (replacing `owner`), `attention` plus the
   opaque `status`, exact spawn, input acks, `closeInput` and signals only. Takeover is arranged
   between Batty and kolo, not through Belfry. *(Recommended.)*
3. **Restore reaps only the caller's own processes,** using `creator`. *(Required: otherwise every
   Batty relaunch kills kolo's processes.)*
4. **Attention opens a Pane only with the Settings opt-in on,** off by default. *(Recommended.)*
5. **Where a Pane for an Agora room appears:** the Session linked to that room's Project, else a
   Session named after the room. *(Recommended; open to the user.)*
6. **Timing:** prototype items 1 and 2 now, independently of Belfry; build after 1.6.0.
   *(Recommended.)*
7. **kolo-side work, to file in Agora once you approve this doc:** the `kolo runner` control
   socket and the takeover and handback CLI, re-adopting processes after a reload, and a stable
   MCP endpoint per process. The env of a long-lived process then holds that endpoint's
   per-process secret instead of a run token; same secrecy rules. *(Recommended.)*
