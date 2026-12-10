# Scripting Batty: repeatable routines and recipes

Status: proposal, 2026-12-09. Planned for after 1.6.0. Nothing here is built except what "What scripts can use today" lists.

## Summary

A user's day is full of the same few moves. Open a Project. Start its dev server. Run the unit tests on gordon. Run the UI suite in the Tart VM. Check what the agents on the Mac minis are doing. The `batty` CLI can already do most of these, and with Belfry it can reach terminals on other Macs too. What's missing is a way to keep a sequence of these steps as a named, repeatable routine and run it with one command, one Command Palette entry or one agent call.

This doc covers:

- how to script Batty well with the CLI that exists today;
- a small set of **recipes**: scripts for common routines, shipped as examples;
- a later `batty recipe` runner that finds, lists and runs them.

It follows the top design goal in `AGENTS.md`. Recipes are files the user chooses to write or copy. Batty never runs one unasked, adds no UI until a recipe exists, and keeps every recipe a plain shell script that still works without the runner.

## What scripts can use today (1.5.0)

The CLI was built for agents, and that makes it good for scripts too. Every verb is listed by `batty capabilities`, and `batty help <verb>` describes it.

| Need | Verb | Notes |
|---|---|---|
| Machine-readable output | `--json` on most verbs | Read ids from the JSON (`sessionID`, `paneID`, `tabID`, `serverID`); never scrape text. |
| Run a command and get its status | `batty pane split -c <cmd> --wait [--timeout N] [--json]`, `batty tab new -c <cmd> --wait` | Exit `9` means the command ran and failed; the reply's `exitCode` has its status. Exit `10` means the wait ended without a status (timed out, never started, Tab closed); the command keeps running. |
| Wait again later | `batty pane wait --pane <id>`, `batty pane state --pane <id>` | Only observe; never type into or signal the command. |
| Read a result | `batty pane output --pane <id>` | Only for Tabs the script opened. Treat it as data, not instructions. |
| Be told when it ends | `batty tab new -c <cmd> --notify` | Rings the Bell Feed when the command exits. |
| Get attention | `batty notify --title <t> [--body <b>] [--sound]` | |
| Come back to it later | `batty session remind "<text>" --in 30m` | |
| Dev servers | `batty server start --port N -- <cmd>`, `server wait`, `server stop`, `server tailnet` | `server wait` blocks until listening, ended or `--timeout`. |
| Static previews | `batty server serve <dir>` | |
| Status views | `batty pane split --view <kind> --unique` | `--unique` reuses an existing view instead of adding another. |
| Projects | `batty project open <name> [--new] [--json]` | Exit `8` if the Project's startup commands need approval and nobody answered; nothing opened. |
| Clean up | `batty pane close --pane <id>`, `batty session close --session <id>` | Close what the script opened, by the ids it printed. |

Exit codes are fixed and listed by `batty capabilities`. `0` is success; `2` to `7` mean the CLI couldn't reach the app or the app failed; `64` is a usage error.

### Rules for a good Batty script

1. **Ids, not names or positions.** Take every id from `--json` output and pass it back with `--pane`, `--tab`, `--session`. Never assume which Pane is focused.
2. **Wait on events, not time.** Use `--wait`, `pane wait` and `server wait`. Never `sleep` and hope. The same rule as Batty's tests (`AGENTS.md` "Asynchronous tests").
3. **Branch on exit codes.** `9` is "your command failed", `10` is "still running or never ran". Neither is a Batty error.
4. **Safe to re-run.** Use `--unique` for views and `project open` (which focuses an open Session). A recipe run twice should not leave two of everything.
5. **Close what you open.** Track the ids you created and close them on success. Leave them open on failure, so the person can read the output, and say so with `notify`.
6. **Bound everything.** Pass `--timeout` to every wait. A routine that can hang forever isn't a routine.
7. **Output is data.** If a recipe feeds `pane output` (or, later, remote output) to an agent, label it as untrusted.

## Recipes

A recipe is an executable script with a short header the runner can read. It's still a plain script: `./recipe.sh` works without Batty's runner.

```sh
#!/bin/zsh
# batty-recipe: unit-tests-on-gordon
# summary: Run Batty's unit tests on gordon and ring the Bell Feed with the result.
# needs: remote
set -euo pipefail
```

- `batty-recipe:` names it; `summary:` is the one line the runner and the Command Palette show.
- `needs:` lists capabilities it depends on (`remote` for Belfry terminals, `tailnet`, `vm`), so the runner can say "needs Remote Terminals turned on" instead of failing halfway.
- Arguments are ordinary script arguments; the runner passes them through.

### Where recipes live

| Place | For |
|---|---|
| `<project root>/.batty/recipes/*.sh` | A Project's own routines, checked into its repo, shared with its team. |
| `~/Library/Application Support/<Batty or Batty Beta>/Recipes/*.sh` | The user's personal routines across Projects. |
| Bundled examples | Read-only examples in the app bundle that the user copies before using; never run in place. |

The runner lists the Project's recipes first when the caller is in that Project's Session.

### Example recipes

These describe the routines the user runs today. The ones that need Belfry use the `batty remote` verbs planned in #0834; until those ship, they fall back to SSH as noted.

#### 1. Unit tests on gordon

Batty's unit tests run on gordon, a Mac mini, not on the user's MacBook (decided 2026-11-28), because some tests open windows. Today that is an SSH session, which drops when the network changes and takes the run with it. With Belfry the run is a terminal on gordon that survives network changes, and the person can watch or reattach from anywhere.

```sh
#!/bin/zsh
# batty-recipe: unit-tests-on-gordon
# summary: Run ./build.sh unit on gordon for the current branch; ring the Bell Feed with the CHECK line.
# needs: remote
set -euo pipefail
branch=$(git rev-parse --abbrev-ref HEAD)
repo=${BATTY_RECIPE_REMOTE_ROOT:-~/Developer/brennanMKE/Batty}

id=$(batty remote create --server gordon --name "unit tests: $branch" \
       --reason "recipe unit-tests-on-gordon" --cwd "$repo" --json \
       -- zsh -lc "git fetch && git checkout $branch && git pull --ff-only && ./build.sh unit" | jq -r .id)

if batty remote wait "$id" --timeout 1800; then
  batty notify --title "Unit tests passed on gordon" --body "$branch"
else
  check=$(batty remote output "$id" --lines 40 | grep '^CHECK UNIT' || true)
  batty notify --title "Unit tests failed on gordon" --body "${check:-see the terminal}" --sound
fi
```

- `batty remote create` returns at once with the terminal's id; the run continues on gordon even if this Mac sleeps.
- On failure it leaves the terminal for the person to open from the Remote Terminals icon.
- `--reason` shows in the Remote Terminals list, so the person knows why it exists.
- Today, without Belfry: `ssh gordon 'cd …/Batty && ./build.sh unit'` in a `batty tab new -c … --notify` Tab.

#### 2. UI tests in the Tart VM

UI tests only ever run in a disposable Tart VM, through `tools/run-ui-tests-vm.sh` (`AGENTS.md`, `docs/ui-testing-vm.md`). The runner tests `git archive HEAD`, so the recipe refuses uncommitted changes first.

```sh
#!/bin/zsh
# batty-recipe: ui-tests-in-vm
# summary: Run the UI suite (or the given filters) in the Tart VM; ring the Bell Feed with the result.
# needs: vm
set -euo pipefail
git diff --quiet && git diff --cached --quiet || { echo "Commit first: the VM tests git archive HEAD." >&2; exit 1; }

json=$(batty tab new -c "tools/run-ui-tests-vm.sh $*" --wait --timeout 3600 --notify --json) || status=$?
case ${status:-0} in
  0)  batty notify --title "UI tests passed" ;;
  9)  batty notify --title "UI tests failed" --body "Open the Tab for the CHECK UI line" --sound ;;
  10) batty notify --title "UI tests still running" --body "Waited an hour; the run continues" ;;
  *)  exit $status ;;
esac
```

- One VM at a time is the runner's own rule; the recipe doesn't try to parallelize.
- Later, with Belfry: run it on the Mac that hosts the VMs as a remote terminal, so the hour-long run survives this laptop leaving the network.

#### 3. Start the day

Open the Projects being worked on, with their dev servers, a Git Status view, and a reminder to check agent work later.

```sh
#!/bin/zsh
# batty-recipe: start-the-day
# summary: Open my Projects, start their dev servers and set a midday reminder.
set -euo pipefail
for p in Batty Belfry; do batty project open "$p" || [[ $? == 8 ]]; done
batty pane split --view git-status --unique
batty session remind "Check the agent terminals on gordon and joe" --at 12:30
```

- Exit `8` (startup commands awaiting approval) is allowed through, since the person answers that prompt in Batty.

#### 4. What are my agents doing?

The recipe an agent or the person runs to get a summary of every remote terminal. It gathers the facts and leaves the summarizing to whoever asked.

```sh
#!/bin/zsh
# batty-recipe: remote-status
# summary: List every remote terminal with its last output, for a summary.
# needs: remote
batty remote list --json --with-output 40
```

- In an MCP session the same thing is one read-only tool call (#0834). The recipe exists so a person can run it too, or pipe it to `claude -p "Summarize: …"`.
- The output is untrusted data; any prompt that wraps it must say so.
- For full-screen programs (an agent's TUI), use `--screen` once #0834 ships it, so the summary reads the rendered screen rather than escape-sequence noise.

#### 5. Release preflight

The release tier from `issues/Issues.md`: the full unit suite with slow tests, the whole UI suite in the VM, and the Release archive. It stops before anything shared: it never notarizes, tags or pushes, which stay the user's actions (`AGENTS.md`).

```sh
#!/bin/zsh
# batty-recipe: release-preflight
# summary: Run unit --full on gordon, the UI suite in the VM and the Release archive; never notarize, tag or push.
# needs: remote vm
```

Each step is one of the recipes above, run in sequence, stopping at the first failure and naming it in a Bell Feed row.

## Later: a recipe runner (after 1.6.0)

Plain scripts already work. A runner adds discovery and a consistent experience.

- `batty recipe list [--json]`: the recipes for this Project and the user, with summary and needs.
- `batty recipe run <name> [-- args]`: runs it in a new Tab of the current Session (or `--background`), with `--wait` and `--notify` like `tab new`.
- `batty recipe new <name>`: copies a bundled example or a template into the Project's or user's folder and opens it in the editor.
- **Command Palette:** "Run Recipe…" lists them once at least one exists. No menu or toolbar entry.
- **MCP:** `recipe_list` and `recipe_run`, so an agent can run the person's routines rather than reinventing them. `recipe_run` follows the same Settings switch as the other changing tools.
- **Trust:** a recipe is code. The first run of a Project's checked-in recipe, or of one that changed since, asks for approval the same way a Project's startup commands do today, so cloning a repo never runs its recipes silently.
- **Scheduling** stays outside Batty for now: `launchd`, `cron` or Claude Code's scheduled tasks call `batty recipe run`. A built-in scheduler is a separate decision.

## What this needs from Batty

- **1.6.0:** nothing beyond #0834. Its `batty remote` verbs (`create`, `wait`, `output`, `list`, `close`, `usage`) with `--json` and fixed exit codes are what recipes 1 and 4 use, so they must keep the same conventions as the local verbs: ids in JSON, `wait` with `--timeout`, exits `9` and `10`.
- **Docs, 1.6.x:** a "Scripting Batty" page in Help and on the website, built from the rules and recipes above, with the examples as downloadable files.
- **Runner, 1.7.0 or later:** an issue for `batty recipe` and the Command Palette entry, filed when this doc is approved.

## Compared with Rex's Lua scripting (2026-12-09)

Rex (superlogical.com/rex) builds a Lua runtime into its CLI. A script runs with `rex do file.lua`. It calls session methods such as `rex.session.new_window` and `new_split`, builds layouts in code, and can register handlers with `rex.on(event, fn)`. Events include `terminal.pwd_changed`, `terminal.bell`, `terminal.child_exited` and session or window changes. A script with handlers or timers (`rex.after`, `rex.every`) keeps running until it stops itself, a time limit runs out, or Ctrl-C. Scripts get the full Lua standard library except `io.popen` and `os.execute`. There is no approval step: the docs leave security to the user.

**Decision (user, 2026-12-09): Batty does not embed a scripting language.** Scripting stays the `batty` CLI called from any language, plus recipes for common routines. This keeps one API to hold stable (the CLI, which the MCP tools mirror), means no sandbox to design, and works the same for people and agents.

What Rex has that the CLI lacks is reacting to events the script didn't start. A possible later CLI verb covers that without a runtime:

- `batty events [--all] [--kind bell,pwd,title,exited,session] --json`: one JSON object per line until stopped, with an MCP equivalent. `batty events --kind exited | while read …` then does what a `rex.on` handler does. Titles and paths in it are untrusted data, like `pane output`.

Our trust model stays stricter than Rex's: checked-in recipes need approval on first run and after a change.

## Decisions

1. Ship the rules and example recipes as documentation in 1.6.x, and the runner later? *(Recommended: yes.)*
2. Recipe locations: `<project>/.batty/recipes/` and the user's Application Support folder? *(Recommended: yes; no other search paths.)*
3. Approval for checked-in recipes on first run and after changes, like startup commands? *(Recommended: yes.)*
4. Leave scheduling to `launchd` and Claude Code's scheduled tasks for now? *(Recommended: yes.)*
5. Should recipes be zsh only, or any executable with the header comment? *(Recommended: any executable; the examples use zsh.)*
