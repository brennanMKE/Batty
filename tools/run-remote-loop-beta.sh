#!/bin/zsh
# run-remote-loop-beta.sh — the remote terminal loop on this Mac (#1251): the
# installed Batty Beta against a throwaway `belfry-beta test-server`, with nobody
# asked. The same scenarios and checker as tools/run-remote-loop-vm.sh, in a few
# minutes and without a VM.
#
# It uses the Betas only. It stops before it touches anything when what it is
# about to talk to is Batty, Belfry, or a server that this run didn't start; when
# a program runs in one of Batty Beta's terminals; when another copy of Batty Beta
# runs; or when Batty Beta has a gateway of its own, since then the user has paired
# servers in it.
#
# Per run:
#   1. Start again in an empty environment: a terminal of a Belfry server has
#      BELFRY_* variables that lead to that server.
#   2. Clean up after a run that was killed, take the lock, check the above.
#   3. Build Belfry's main, or take the build kept for its commit; with --app,
#      install that Batty Beta and keep the one it replaces.
#   4. Start the server and pair with it in a client folder of the run's own.
#      Bootstrap Batty Beta's own BattyGateway with that folder. Turn on Remote
#      Terminals and agent control. Restart Batty Beta in the background.
#   5. Run the scenarios. Nothing is clicked and no picture of the screen is taken.
#   6. Always, also after a failure or a signal: close the run's Tabs, stop the
#      server and the gateway, put Batty Beta's settings, its saved Projects and its
#      gateway's files about remote servers back, restart Batty Beta or leave it
#      closed, as it was.
#
# Usage:
#   tools/run-remote-loop-beta.sh [--scenario <list> | --full] [--app <Batty Beta.app>] \
#       [--belfry <commit-ish>] [--expect <check-id>=<json>]... [--dry-run]
#   tools/run-remote-loop-beta.sh --with-projects-in-batty-beta --scenario project-start[,...]
#   tools/run-remote-loop-beta.sh --restore-app     # back to the app that --app replaced
#
# Scenarios: create, drop, half-open, half-open-path, relaunch, relaunch-quick, requests, changes, ask-dropped,
# ask-unanswered, show-unanswered, unshown-many, needs-you-alone and server-back
# (two minutes each: only with --full or by name), no-client, close-keeps, child-request, show-ask, split, split-wait, tab-new, unshown,
# unshown-elsewhere, unshown-ended, unshown-question, child, modes-late, control-named, needs-you, ended, server-gone,
# view-only. Questions stay unanswered here: what needs Allow (show-several, #1330) can only
# come in the VM. server-restart kills the run's own test server and starts it again on its folder,
# twice; only by name.
#
# The project-... scenarios belong in the VM. They save Projects in Batty Beta and
# bring it to the front, where what somebody types would go, and what the user has
# allowed for this Mac doesn't cover that. So --full leaves them out, and one asked
# for by name is refused without --with-projects-in-batty-beta. Give that only when
# the user has said yes to it: project-save, project-start, project-again, project-relaunch,
# project-relaunch-elsewhere, project-relaunch-closed, project-relaunch-ended,
# project-relaunch-away,
# project-ended, project-frozen, project-dropped, project-twice, project-elsewhere,
# project-ended-tab, project-detach, project-arranged, project-arranged-both,
# project-arranged-away, project-added, project-reconnect-held, project-end,
# project-end-frozen.
# The last line is CHECK REMOTE-BETA: PASSED|FAILED|ERROR (detail).
# Exit 0, 1 or 2, 129/130/143 interrupted. Results: build/remote-loop/beta-<run-id>/.
# --abort <scenario> stops that scenario half way, to see that the ones after it
# aren't harmed; such a run always ends ERROR.
# See docs/ui-testing-vm.md, "The loop on this Mac".

if [[ "${REMOTE_LOOP_CLEAN:-}" != 1 ]]; then
  exec /usr/bin/env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" TMPDIR="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=en_US.UTF-8 REMOTE_LOOP_CLEAN=1 /bin/zsh -f "${0:A}" "$@"
fi
unset REMOTE_LOOP_CLEAN

set -u
zmodload zsh/datetime zsh/system

REPO="${0:A:h:h}"
APP="/Applications/Batty Beta.app"
CLI="$APP/Contents/Resources/bin/batty"
BUNDLE_ID="co.sstools.Batty.beta"
GATEWAY_LABEL="$BUNDLE_ID.gateway"
OPT_IN_KEY="co.sstools.Batty.remoteTerminalsEnabled"
AGENT_CONTROL_KEY="co.sstools.Batty.remoteAgentControl"
KEEP_KEY="co.sstools.Batty.keepTerminalsRunningWhenBattyQuits"
TEAM=XV8BAAVZ6V
HELPER="$REPO/tools/remote-loop-helper.py"
LOOP_DIR="$REPO/build/remote-loop"
# Per user too: a worktree is removed once its branch is merged.
KEPT="$HOME/Library/Application Support/Batty Remote Loop"
# The gateway writes these whatever BELFRY_CLIENT_HOME says.
GATEWAY_DIR="$HOME/Library/Application Support/$BUNDLE_ID/Belfry"
# With what the user approved in each Project.
PROJECTS="$HOME/Library/Application Support/Batty Beta/projects.json"
GATEWAY_FILES=("$GATEWAY_DIR/paired-server-addresses.json" "$GATEWAY_DIR/shared-store-import.json")
# Per user, not per worktree. What a killed run left to undo is in here.
PRIVATE="${TMPDIR:A}/batty-remote-loop-beta"
LOCK="$PRIVATE.lock"
STATE="$PRIVATE/state"
OPENED="$PRIVATE/tabs"
# These save Projects in Batty Beta, and `batty project open` activates it, as a click would.
FRONT=(project-save project-start project-again project-relaunch project-relaunch-elsewhere project-relaunch-closed project-relaunch-ended project-relaunch-away project-ended project-frozen project-dropped project-twice project-elsewhere project-ended-tab project-detach project-arranged project-arranged-both project-arranged-away project-added project-reconnect-held project-end project-end-frozen)
REAL=(create drop half-open half-open-path relaunch relaunch-quick requests changes ask-dropped ask-unanswered no-client close-keeps child-request show-ask split split-wait tab-new show-unanswered unshown unshown-elsewhere unshown-ended unshown-many unshown-question child modes-late control-named needs-you needs-you-alone ended server-back "${FRONT[@]}" server-restart server-gone view-only)
# Batty gives an open question 100 s, and other scenarios restart the app or freeze
# the server meanwhile, so these can't run beside them. needs-you-alone waits for
# the app's own poll, twice, and server-back for its last try and then the poll. A
# server makes only six new terminals a minute, and unshown-many needs eleven.
SLOW=(ask-unanswered show-unanswered unshown-many needs-you-alone server-back)
# Not with --full either.
BY_NAME=(server-restart)
STEP_SECS=420
uid=$(/usr/bin/id -u)

CHECK_LINE=""; LOCKED=0; OWN_COMMAND=0; TOUCHED=0; STEPPING=0; RESULTS_DIR=""; D=""; BELFRY_SHA=""; APP_VERSION=""
log() { print -r -- "==> $*"; [[ -n "$RESULTS_DIR" ]] && print -r -- "==> $*" >> "$RESULTS_DIR/summary.txt"; return 0; }
fail() { print -r -- "!! $*" >&2; CHECK_LINE="CHECK REMOTE-BETA: ERROR ($*)"; exit 2; }

# Runs EXIT_HANDLER on every way out, also when a signal comes while a function runs.
source "$REPO/tools/exit-lib.zsh"
source "$REPO/tools/remote-loop-scenarios.zsh"

# --- What the scenarios ask for ---------------------------------------------------

shot() { :; }
# macOS asks for a password before a program may look into another.
app_sample() { :; }
app_said() { :; }
opening() { print -r -- "$1" > "$PRIVATE/opening"; }
opened() { print -r -- "$1" >> "$PRIVATE/tabs"; /bin/rm -f "$PRIVATE/opening"; }

# -a: without it pgrep leaves out what this runner itself runs in.
# -ww: without it ps cuts the line at a terminal's width.
app_pid() {
  local p
  for p in $(/usr/bin/pgrep -ax "Batty Beta"); do
    [[ "$(/bin/ps -wwo comm= -p $p)" == "$APP/Contents/MacOS/Batty Beta" ]] && { print $p; return 0; }
  done
  return 0
}
# A copy from Xcode shares the settings, the files and the CLI's way to the app.
other_copy() {
  local p c
  for p in $(/usr/bin/pgrep -ax "Batty Beta"); do
    c=$(/bin/ps -wwo comm= -p $p)
    [[ -z "$c" || "$c" == "$APP/Contents/MacOS/Batty Beta" ]] || { print -r -- "$c"; return 0; }
  done
  return 0
}
# A signal, since asking the app to quit with an Apple event needs a permission.
# Batty Beta saves its Tabs every 2 s and not at a signal, so this waits until the
# saved ones are those it has now.
LAYOUT="$HOME/Library/Application Support/Batty Beta/terminal-layout.json"
layout_saved() {
  tmo 20 "$CLI" list --json < /dev/null 2>/dev/null | /usr/bin/python3 -I -c '
import json, sys
def tabs(n):
    if isinstance(n, dict): return [t["id"] for t in n.get("tabs") or []] + [x for k, v in n.items() if k != "tabs" for x in tabs(v)]
    return [x for v in n for x in tabs(v)] if isinstance(n, list) else []
now, saved = set(tabs(json.load(sys.stdin))), open(sys.argv[1]).read()
opened = set(open(sys.argv[2]).read().split())
sys.exit(0 if all(t in saved for t in now) and not any(t in saved for t in opened - now) else 1)' "$LAYOUT" "$PRIVATE/tabs" 2>/dev/null
}
quit_app() {
  local pid=$(app_pid) deadline=$(( SECONDS + 30 ))
  [[ -n "$pid" ]] || return 0
  [[ ! -s "$PRIVATE/tabs" ]] || wait_for 20 "Batty Beta has saved its Tabs" layout_saved
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null; do
    (( SECONDS < deadline )) || err "timeout: Batty Beta exits after SIGTERM"
    sleep 0.5
  done
}
# Just after the app has ended, macOS can still take it for running and refuse (error -600).
open_background() { wait_for 20 "macOS opens Batty Beta" tmo 30 /usr/bin/open -g -a "$APP"; wait_for 60 "batty ping answers after launch" tmo 10 "$CLI" ping; }
open_real() {
  /usr/bin/defaults write "$BUNDLE_ID" "$OPT_IN_KEY" -bool YES || err "defaults write"
  open_background
  wait_json 30 "the app lists its first Tab" first-tab 'tabs()' list --json
  [[ -z "${stops:-}" ]] || err "stopped on purpose (--abort)"
}

# The children of a process that this runner started itself, never any by name.
signal_children() { local c; for c in $(/usr/bin/pgrep -P "$2"); do kill -"$1" "$c" 2>/dev/null; done; return 0; }
proc_start() {  # proc_start <name> <stdout> <stderr> <command...>: lives no longer than this runner
  local name=$1 out=$2 errors=$3; shift 3
  /usr/bin/python3 -I "$HELPER" guard "$$" "$@" > "$out" 2> "$errors" < /dev/null &!
  print -r -- $! > "$PRIVATE/$name.pid"
}
proc_stop() {
  local pid=$(/bin/cat "$PRIVATE/$1.pid" 2>/dev/null) deadline=$(( SECONDS + 25 ))
  /bin/rm -f "$PRIVATE/$1.pid"
  [[ -n "$pid" && "$(/bin/ps -wwo command= -p $pid)" == *"remote-loop-helper.py guard "* ]] || return 0
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null; do (( SECONDS < deadline )) || { signal_children KILL "$pid"; kill -KILL "$pid"; return 0; }; sleep 0.2; done
}

server_start() { proc_start server "$STATE/ready.json" "$STATE/server.err" "$BELFRY" test-server "$@"; }
server_stop() {
  local pid=$(state pid)
  # A frozen server can't end.
  [[ -n "$pid" ]] && is_test_server "$pid" && kill -CONT "$pid"
  proc_stop server
}
# Nothing is paired, stopped or sent a signal before this says that the server is ours.
server_allowed() {
  local home=$(state home) problem
  problem=$(/usr/bin/python3 -I -c '
import json, os, sys
d = json.load(open(sys.argv[1]))
ok = {
    "variant": d.get("variant") == "beta",
    "instance": str(d.get("instance")).startswith("test-loop-"),
    "port": d.get("port") not in range(7600, 7700) and d.get("address") == "127.0.0.1:%s" % d.get("port"),
    "home": os.path.basename(str(d.get("home"))).startswith("belfry-test-") and "/Library/Application Support/" not in str(d.get("home")),
    "socket": str(d.get("socket")).startswith(str(d.get("home")) + "/"),
}
print(", ".join(k for k, v in ok.items() if not v))' "$STATE/ready.json") || problem="ready line"
  [[ -z "$problem" ]] || err "refusing: the server isn't a throwaway one ($problem)"
  is_test_server "$(state pid)" || err "refusing: the server's pid isn't a test server's"
  # The guard's own child: no other process can have its pid while the guard runs.
  local parent=$(/bin/ps -o ppid= -p "$(state pid)") guard=$(/bin/cat "$PRIVATE/server.pid" 2>/dev/null)
  [[ -n "$guard" && "${parent// /}" == "$guard" ]] || err "refusing: this run didn't start the server with the pid of the ready line"
}
relay_down() { proc_stop relay; /bin/rm -f "$STATE/relay-ready"; }
relay_up() {
  proc_start relay /dev/null "$PRIVATE/relay.err" /usr/bin/python3 -I "$HELPER" relay $RELAY_PORT "$(state port)" "$STATE/relay-ready"
  wait_for 20 "the relay listens" test -s "$STATE/relay-ready"
}

gateway_registered() { tmo 20 /bin/launchctl print "gui/$uid/$GATEWAY_LABEL" < /dev/null 2>/dev/null; }
# launchctl says 113 for a job it doesn't have. Anything else, a timeout too, isn't that.
gateway_gone() { gateway_registered >/dev/null; (( $? == 113 )); }
gateway_is_ours() { gateway_registered | /usr/bin/grep -qF "path = $PRIVATE/gateway.plist"; }
gateway_stop() {
  local deadline=$(( SECONDS + 20 ))
  gateway_is_ours || { gateway_gone; return; }
  tmo 20 /bin/launchctl bootout "gui/$uid/$GATEWAY_LABEL" < /dev/null >/dev/null 2>&1
  until gateway_gone; do (( SECONDS < deadline )) || return 1; sleep 0.2; done
}
gateway_start() {
  gateway_stop || err "refusing: Batty Beta has a gateway of its own, or launchd doesn't let go of this run's"
  /usr/bin/python3 -I -c '
import plistlib, sys
label, program, client, out = sys.argv[1:]
with open(out, "wb") as f:
    plistlib.dump({"Label": label, "Program": program, "ProgramArguments": [program], "MachServices": {label + ".xpc": True},
                   "ProcessType": "Interactive", "EnvironmentVariables": {"BELFRY_CLIENT_HOME": client}}, f)' \
    "$GATEWAY_LABEL" "$APP/Contents/Resources/bin/BattyGateway" "$STATE/client" "$PRIVATE/gateway.plist" || err "gateway plist"
  tmo 20 /bin/launchctl bootstrap "gui/$uid" "$PRIVATE/gateway.plist" < /dev/null || err "launchd refused the gateway"
}
helpers_start() { gateway_start; }

# --- Leaving Batty Beta as it was ---------------------------------------------------

setting() { /usr/bin/defaults read "$BUNDLE_ID" "$1" 2>/dev/null || print absent; }
helper() { /usr/bin/python3 -I "$HELPER" "$@"; }
# A scenario outlives a runner that is killed, so its pid is kept too.
step_stop() {
  local pid=$(/bin/cat "$PRIVATE/step.pid" 2>/dev/null)
  [[ -n "$pid" && "$(/bin/ps -wwo command= -p $pid)" == *"run-remote-loop-beta.sh"* ]] || return 0
  kill -STOP "$pid"
  signal_children TERM "$pid"; kill -KILL "$pid"
  return 0
}
# Undoes a run, this one or one that was killed. Each part is tried whatever
# happened to the others; what couldn't be undone is printed, and then what it
# needs is kept, so the next run tries again.
# `before` goes first: with it and without the rest, no run could undo this one.
undo() {
  local left
  left=$(undo_parts 2>> "$PRIVATE/undo.err") || left+="${left:+$'\n'}undoing stopped half way"
  if [[ -n "$left" ]]; then print -r -- "$left"; else /bin/rm -f "$PRIVATE/before"; /bin/rm -rf "$PRIVATE"; fi
}
# A runner that is killed leaves its subshells, which go on quitting the app or
# undoing the run. Two at once would harm each other, so the next run lets them
# finish. They have the command line of their runner, which it left in this file:
# another runner without a parent, this one or one of exit-selftest.py, isn't
# meant. Not a scenario either: undo ends that one.
COMMAND="$PRIVATE.command"
wait_for_killed_run() {
  local deadline=$(( SECONDS + 240 )) killed="$(/bin/cat "$COMMAND" 2>/dev/null)" step pid parent command found
  while [[ -n "$killed" ]]; do
    found=""; step=$(/bin/cat "$PRIVATE/step.pid" 2>/dev/null)
    while read -r pid parent command; do
      [[ "$parent" == 1 && "$pid" != "$$" && "$pid" != "$step" && "$command" == "$killed" ]] && found=1
    done < <(/bin/ps -axwwo pid=,ppid=,command=)
    [[ -n "$found" ]] || break
    (( SECONDS < deadline )) || return 1
    /bin/sleep 0.5
  done
  OWN_COMMAND=1
  read -r command < <(/bin/ps -wwo command= -p $$) && print -r -- "$command" > "$COMMAND"
}
# A run that stopped between opening a Session and learning its Tab knows only the
# folder. The app may still be opening it.
find_opening() {
  local folder=$(/bin/cat "$PRIVATE/opening" 2>/dev/null) deadline=$(( SECONDS + 10 )) tab=""
  [[ -n "$folder" ]] || return 0
  while :; do
    tmo 20 "$CLI" list --json < /dev/null > "$D/opening.json" 2>/dev/null
    tab=$(helper session-tab "$D/opening.json" "$folder" 2>/dev/null)
    [[ -z "$tab" ]] || { opened "$tab"; return 0; }
    (( SECONDS < deadline )) || break
    sleep 1
  done
  [[ -s "$D/opening.json" ]] || print -r -- "Batty Beta doesn't say whether the run's second Session is open"
}
# A run that stopped inside `remote open` or `remote attach` doesn't know the Tab.
# `remote list` doesn't name it: Ctrl-C and SIGKILL end the run's server too. The
# app's saved Tabs do, with the pin of their server, which only this run's has.
find_remote_tabs() {
  local tab pin=$(state pin)
  [[ -n "$pin" ]] || return 0
  # What the stopped command began can still be on its way, and the app saves its
  # Tabs every 2 s.
  [[ -z "$(app_pid)" ]] || /bin/sleep 4
  for tab in $(/usr/bin/python3 -I -c '
import json, sys
def tabs(n):
    if isinstance(n, dict): return [t for t in n.get("tabs") or []] + [x for k, v in n.items() if k != "tabs" for x in tabs(v)]
    return [x for v in n for x in tabs(v)] if isinstance(n, list) else []
print(*{t["id"] for t in tabs(json.load(open(sys.argv[1]))) if (t.get("remote") or {}).get("serverPin") == sys.argv[2]})' "$LAYOUT" "$pin" 2>/dev/null); do
    /usr/bin/grep -qxF "$tab" "$PRIVATE/tabs" 2>/dev/null || print -r -- "$tab" >> "$PRIVATE/tabs"
  done
}
undo_parts() {
  local tab was
  [[ -f "$PRIVATE/before" ]] || return 0
  D="$PRIVATE/undo"; /bin/mkdir -p "$D"
  step_stop
  find_remote_tabs
  # Its Tabs can only be closed in the open app.
  [[ -n "$(app_pid)" || ( ! -s "$PRIVATE/tabs" && ! -s "$PRIVATE/opening" ) ]] || ( open_background; wait_json 30 "the app lists its first Tab" first-tab 'tabs()' list --json ) || print -r -- "Batty Beta didn't open to close the run's Tabs"
  if [[ -n "$(app_pid)" ]]; then
    find_opening
    for tab in $(/bin/cat "$PRIVATE/tabs" 2>/dev/null); do tmo 20 "$CLI" tab close --tab "$tab" --json < /dev/null >/dev/null 2>&1; done
    tmo 20 "$CLI" list --json < /dev/null > "$D/list.json" 2>/dev/null
    for tab in $(/bin/cat "$PRIVATE/tabs" 2>/dev/null); do /usr/bin/grep -qF "\"$tab\"" "$D/list.json" && print -r -- "Tab $tab is still open"; done
    [[ ! -s "$PRIVATE/tabs" || -s "$D/list.json" ]] || print -r -- "Batty Beta doesn't say whether the run's Tabs are closed"
  fi
  ( quit_app ) || print -r -- "Batty Beta didn't quit"
  # The open app has them in memory, and would write the run's own back.
  if [[ -n "$(app_pid)" ]]; then
    print -r -- "Batty Beta still runs, so its Projects aren't restored"
  else
    # A killed run from before #1023 kept nothing of them.
    [[ ! -d "$PRIVATE/projects" ]] || helper projects back "$PRIVATE/projects" "$PROJECTS" "$PRIVATE" || print -r -- "Batty Beta's Projects aren't restored"
  fi
  if gateway_stop; then
    helper files back "$PRIVATE/files" "${GATEWAY_FILES[@]}" || print -r -- "the gateway's files in $GATEWAY_DIR aren't restored"
  else
    print -r -- "a gateway is still registered as $GATEWAY_LABEL, so its files aren't restored either"
  fi
  relay_down; server_stop; proc_stop log
  # A run that stopped while its server restarted.
  drop_home || print -r -- "the test server's folder $(state home) isn't removed"
  read -r was < "$PRIVATE/before"
  helper settings back "$BUNDLE_ID" "$PRIVATE/settings.plist" || print -r -- "Batty Beta's settings for remote terminals aren't restored"
  [[ "$was" == running ]] && { ( open_background ) || print -r -- "Batty Beta didn't start again"; }
  return 0
}

# What `swap` closed and hasn't opened again, in this run or one that was killed.
REOPEN="$KEPT/reopen"
reopen_app() {
  [[ -e "$REOPEN" ]] || return 0
  [[ -n "$(app_pid)" ]] || ( D=""; open_background ) > /dev/null || return 1
  /bin/rm -f "$REOPEN"
}

cleanup() {
  local rc=$1 left line
  # A signal can come before the step's pid is saved.
  (( STEPPING )) && [[ ! -s "$PRIVATE/step.pid" && -n "${!:-}" ]] && print -r -- $! > "$PRIVATE/step.pid"
  if (( TOUCHED )); then
    log "Putting Batty Beta back as it was"
    left=$(undo 2>&1) || left+="${left:+$'\n'}undoing stopped half way"
    if [[ -n "$left" ]]; then
      for line in "${(@f)left}"; do log "NOT UNDONE: $line"; done
      if (( rc == 0 )); then
        rc=2; CHECK_LINE="CHECK REMOTE-BETA: ERROR (Batty Beta isn't as it was: ${left%%$'\n'*})"
        judge "${STEP_ERRORS[@]}" --step-error "collect=Batty Beta isn't as it was: ${left%%$'\n'*}" >/dev/null 2>&1
      fi
    fi
  fi
  (( ! LOCKED )) || reopen_app || log "NOT UNDONE: Batty Beta didn't start again"
  (( OWN_COMMAND )) && /bin/rm -f "$COMMAND"
  (( LOCKED )) && /bin/rm -f "$LOCK"
  if [[ -z "$CHECK_LINE" ]]; then
    if (( INTERRUPTED )); then CHECK_LINE="CHECK REMOTE-BETA: ERROR (interrupted)"; else CHECK_LINE="CHECK REMOTE-BETA: ERROR (aborted, exit $rc)"; rc=2; fi
  fi
  if [[ -n "$RESULTS_DIR" ]]; then
    [[ -s "$RESULTS_DIR/result.json" ]] || judge --error "${${CHECK_LINE#*ERROR \(}%\)}" >/dev/null 2>&1
    print -r -- "$CHECK_LINE" >> "$RESULTS_DIR/summary.txt"
  fi
  print -r -- "$CHECK_LINE"
  return $rc
}
EXIT_HANDLER=cleanup

# --- Arguments and checks --------------------------------------------------------------

SCENARIO_ARG=""; FULL=0; ABORT=""; BELFRY_REF=main; NEW_APP=""; RESTORE=0; PROJECTS_TOO=0; DRY=0; EXPECTS=()
while (( $# )); do
  case "$1" in
    --scenario) SCENARIO_ARG="${2:?--scenario needs a value}"; shift 2 ;;
    --full) FULL=1; shift ;;
    --with-projects-in-batty-beta) PROJECTS_TOO=1; shift ;;
    --app) NEW_APP="${${2:?--app needs a path}:A}"; shift 2 ;;
    --restore-app) RESTORE=1; shift ;;
    --belfry) BELFRY_REF="${2:?--belfry needs a value}"; shift 2 ;;
    --expect) [[ "${2:-}" == */*=* ]] || fail "--expect needs <scenario>/<check>=<json>"; EXPECTS+=(--expect "$2"); shift 2 ;;
    --abort) ABORT="${2:?--abort needs a scenario}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) /usr/bin/sed -n '2,/^$/p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; EXIT_HANDLER=""; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done
asked=( ${(s:,:)SCENARIO_ARG} ); SCENARIOS=()
for sc in "${asked[@]}"; do (( ${REAL[(Ie)$sc]} )) || fail "unknown scenario: $sc (known: ${REAL[*]})"; done
(( ! FULL || ! ${#asked} )) || fail "--full and --scenario exclude each other"
with_projects=( ${FRONT:*asked} )
(( ! ${#with_projects} || PROJECTS_TOO )) || fail "refusing: ${with_projects[1]} saves a Project in Batty Beta and brings it to the front. Run it in the VM; here only if the user has said yes, with --with-projects-in-batty-beta"
(( ! PROJECTS_TOO || ${#with_projects} )) || fail "--with-projects-in-batty-beta needs --scenario with a project-... scenario"
for sc in "${REAL[@]}"; do
  if (( ${#asked} )); then (( ${asked[(Ie)$sc]} )) || continue
  else (( ! ${FRONT[(Ie)$sc]} && ! ${BY_NAME[(Ie)$sc]} && (FULL || ! ${SLOW[(Ie)$sc]}) )) || continue; fi
  SCENARIOS+=("$sc")
done
[[ -z "$ABORT" ]] || (( ${SCENARIOS[(Ie)$ABORT]} )) || fail "--abort names no scenario of this run: $ABORT"

[[ -z "$(/usr/bin/env | /usr/bin/grep -E '^(BELFRY|BATTY)_')" ]] || fail "refusing: BELFRY_* or BATTY_* variables are set"
/usr/bin/shlock -f "$LOCK" -p $$ || fail "another run on this Mac holds the lock (pid $(/bin/cat "$LOCK" 2>/dev/null))"
LOCKED=1
wait_for_killed_run || fail "a run that was killed still goes on"

PREVIOUS="$KEPT/Batty Beta.app"
bundle_id() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null; }
version_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' "$1/Contents/Info.plist" 2>/dev/null | /usr/bin/paste -sd ' ' -; }
team_of() { /usr/bin/codesign -dv "$1" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p'; }
[[ -d "$APP" || ! -d "$PREVIOUS" ]] || { log "Batty Beta is missing; putting back the one a stopped run kept"; /bin/mv "$PREVIOUS" "$APP"; }
[[ "$(bundle_id "$APP")" == "$BUNDLE_ID" ]] || fail "refusing: $APP isn't Batty Beta"
if [[ -e "$REOPEN" ]]; then
  log "Opening Batty Beta again, which a killed run closed"
  reopen_app || fail "Batty Beta doesn't start"
fi

# launchd starts it by a path relative to the app, so its name alone doesn't say
# whose it is; launchd does. One that replaced itself has the whole path.
host_pids() {
  local out rc
  out=$(tmo 20 /bin/launchctl print "gui/$uid/$BUNDLE_ID.host" < /dev/null 2>/dev/null); rc=$?
  (( rc == 0 || rc == 113 )) || return 1
  { print -r -- "$out" | /usr/bin/sed -n 's/^[[:space:]]*pid = \([0-9]*\)$/\1/p'; /usr/bin/pgrep -af "^$APP/Contents/Resources/bin/BattyHost"; } | /usr/bin/sort -u
}
in_use() {
  local names hosts other=$(other_copy)
  [[ -z "$other" ]] || { print -r -- "another copy runs, $other"; return 0; }
  hosts=$(host_pids) || return 1
  names=$(helper busy "$(app_pid)" "${(j:,:)${(f)hosts}}") || return 1
  [[ -z "$names" ]] || print -r -- "${(j: :)${(fu)names}} in its terminals"
}
# Before a killed run is undone too: that restarts Batty Beta.
programs=$(in_use) || fail "can't tell whether Batty Beta is in use"
[[ -z "$programs" ]] || fail "Batty Beta is in use: ${programs[1,120]}"
[[ "$(setting "$KEEP_KEY")" != 0 ]] || fail "refusing: Keep terminals running is off, so a restart would end the terminals in Batty Beta"
if [[ -f "$PRIVATE/before" ]]; then
  log "Undoing what a killed run left"
  exit_ignore_signals; left=$(undo) || left+="undoing stopped half way"; exit_trap_signals
  [[ -z "$left" ]] || fail "an earlier run isn't undone: ${left%%$'\n'*}"
fi

gateway_gone || fail "refusing: Batty Beta has a gateway of its own, so Remote Terminals is in use there"
# The gateway would move the user's key and servers into this run's folder, once.
[[ ! -e "$GATEWAY_DIR/device.key" || -e "${GATEWAY_FILES[2]}" ]] || fail "refusing: Batty Beta has servers from an earlier version that it hasn't taken over yet"

# Batty Beta's parts take calls only from their own team, and launchd starts its
# registered helpers only with the signature they were registered with.
app_problem() {
  local part
  [[ "$(bundle_id "$1")" == "$BUNDLE_ID" ]] || { print -r -- "it isn't Batty Beta"; return; }
  for part in "" /Contents/Resources/bin/{batty,BattyBroker,BattyHost,BattyGateway}; do
    [[ "$(team_of "$1$part")" == "$TEAM" ]] || { print -r -- "${${part:t}:-the app} isn't signed by team $TEAM; build it with \`./build.sh package --sign\`"; return; }
  done
  /usr/bin/codesign --verify --deep --strict "$1" 2>/dev/null || print -r -- "its signature doesn't verify"
}
if [[ -n "$NEW_APP" ]]; then
  problem=$(app_problem "$NEW_APP"); [[ -z "$problem" ]] || fail "--app: $problem"
fi
(( ! RESTORE )) || [[ -d "$PREVIOUS" ]] || fail "--restore-app: no app is kept"
if (( DRY )); then
  for f in run-remote-loop-beta.sh exit-lib.zsh remote-loop-scenarios.zsh remote-loop-belfry.sh; do /bin/zsh -n "$REPO/tools/$f" || fail "zsh -n $f"; done
  /usr/bin/python3 -I "$REPO/tools/remote-loop-check-selftest.py" >/dev/null || fail "remote-loop-check selftest"
  /usr/bin/python3 -I "$REPO/tools/remote-loop-helper-selftest.py" >/dev/null || fail "remote-loop-helper selftest"
  log "Batty Beta $(version_of "$APP") is free to use"
  fail "dry run: nothing tested"
fi

# --- The app to test ---------------------------------------------------------------------

# swap <app>: puts it in place and keeps the one it replaces. No signal stops it
# between closing the old app and opening the new one; each part has a bound.
swap() {
  local staged="$KEPT/new.app" was=$(app_pid)
  /bin/mkdir -p "${staged:h}"; /bin/rm -rf "$staged"
  /usr/bin/ditto "$1" "$staged" || fail "copying $1"
  exit_ignore_signals
  [[ -z "$was" ]] || : > "$REOPEN"
  ( quit_app ) || fail "Batty Beta didn't quit"
  # Moved first: a kept app that is half removed could still be restored.
  /bin/rm -rf "$KEPT/old.app"
  [[ ! -e "$PREVIOUS" ]] || /bin/mv "$PREVIOUS" "$KEPT/old.app" || fail "removing the app kept before"
  # Stopped between the two, the next run puts the kept one back.
  /bin/mv "$APP" "$PREVIOUS" && /bin/mv "$staged" "$APP" || { [[ -d "$APP" ]] || /bin/mv "$PREVIOUS" "$APP"; fail "installing $1"; }
  if ( D=""; open_background ); then
    [[ -n "$was" ]] || ( quit_app )
    /bin/rm -rf "$REOPEN" "$KEPT/old.app"
    log "Installed Batty Beta $(version_of "$APP"); kept $(version_of "$PREVIOUS")"
    exit_trap_signals
    return 0
  fi
  ( quit_app ); /bin/rm -rf "$staged"
  /bin/mv "$APP" "$staged" && /bin/mv "$PREVIOUS" "$APP" || fail "the new Batty Beta doesn't answer batty ping, and the old one couldn't go back; it is $PREVIOUS"
  /bin/rm -rf "$staged"
  reopen_app
  fail "the new Batty Beta doesn't answer batty ping; the old one is back"
}
if (( RESTORE )); then
  swap "$PREVIOUS"
  CHECK_LINE="CHECK REMOTE-BETA: ERROR (app restored: nothing tested)"
  exit 2
fi
[[ -z "$NEW_APP" ]] || swap "$NEW_APP"

# --- The run -------------------------------------------------------------------------------

RUN_ID="beta-$(/bin/date +%Y%m%d-%H%M%S)-$$"
RESULTS_DIR="$LOOP_DIR/$RUN_ID"; R="$RESULTS_DIR"; STREAM="$R/server/stream.log"
STARTED_AT="$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)"
/bin/mkdir -p "$R/host" "$R/server"; : > "$R/summary.txt"; : > "$R/host/started"
SECONDS=0
APP_VERSION="$(version_of "$APP")"
judge() {
  /usr/bin/python3 -I "$REPO/tools/remote-loop-check.py" --level beta --results "$R" --out "$R/result.json" --scenarios "${(j:,:)SCENARIOS}" \
    --app "$APP_VERSION" ${BELFRY_SHA:+--belfry} ${BELFRY_SHA:+$BELFRY_SHA} --started-at "$STARTED_AT" --seconds "$SECONDS" "${EXPECTS[@]}" "$@"
}

built="$("$REPO/tools/remote-loop-belfry.sh" "$BELFRY_REF" 2> "$R/host/belfry.err")" || fail "Belfry $BELFRY_REF: $(/usr/bin/tail -1 "$R/host/belfry.err")"
BELFRY="${built##*$'\n'}/belfry-beta"; BELFRY_SHA="${${BELFRY:h}##*-}"
(( ! ${#with_projects} )) || log "Batty Beta comes to the front now and then: don't type until the run ends"
log "Testing Batty Beta $APP_VERSION with Belfry ${BELFRY_SHA[1,10]}, scenarios ${SCENARIOS[*]}"

/bin/rm -rf "$PRIVATE"; /bin/mkdir -m 700 -p "$PRIVATE" || fail "mkdir $PRIVATE"
RELAY_PORT=$(/usr/bin/python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
helper settings save "$BUNDLE_ID" "$PRIVATE/settings.plist" || fail "saving Batty Beta's settings"
helper files save "$PRIVATE/files" "${GATEWAY_FILES[@]}" || fail "saving the gateway's files"
helper projects save "$PRIVATE/projects" "$PROJECTS" || fail "saving Batty Beta's Projects"
# Last, and whole or not at all: with it, everything above is there to undo from.
TOUCHED=1
{ [[ -n "$(app_pid)" ]] && print running || print closed; } > "$PRIVATE/before.part" && /bin/mv "$PRIVATE/before.part" "$PRIVATE/before" || fail "saving Batty Beta's state"

# step <name> <command...>: in a process of its own, so `err` ends only that step.
detail=""
step() {
  local name=$1 out="$R/host/step-$1.out" began=$SECONDS rc=0; shift
  STEPPING=1
  ( trap - EXIT INT TERM HUP; print -r -- $sysparams[pid] > "$PRIVATE/step.pid"; "$@" ) > "$out" 2>&1 &
  STEP_PID=$!
  print -r -- $STEP_PID > "$PRIVATE/step.pid"
  while kill -0 $STEP_PID 2>/dev/null && (( SECONDS - began < STEP_SECS )); do sleep 0.5; done
  detail=""
  if kill -0 $STEP_PID 2>/dev/null; then
    step_stop
    detail="timeout: $name took more than ${STEP_SECS}s"
  fi
  wait $STEP_PID || rc=$?
  STEPPING=0
  /bin/rm -f "$PRIVATE/step.pid"
  if (( rc != 0 )) && [[ -z "$detail" ]]; then
    detail="$(/usr/bin/grep '^GUEST-ERROR: ' "$out" | /usr/bin/tail -1 | /usr/bin/cut -c 14-300)"
    [[ -n "$detail" ]] || detail="$name: exit $rc"
  fi
  log "$name — $(( SECONDS - began )) s${detail:+, stopped: ${(qqqq)detail}}"
  [[ -z "$detail" ]]
}
start_server() {
  D="$R/server"
  proc_start log "$STREAM" "$R/host/log.err" /usr/bin/log stream --level info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
  wait_for 30 "the log is recorded" test -s "$STREAM"
  real_server loop
  print -r -- "{\"pid\": \"$(app_pid)\"}" > "$D/app.json"
}
run_scenario() {
  D="$R/$1"; /bin/mkdir -p "$D"
  local before=$(app_pid) began=$EPOCHSECONDS stops=""
  [[ "$1" != "$ABORT" ]] || stops=1
  real_scenario "$1"
  [[ -z "$stops" ]] || err "stopped on purpose (--abort)"
  print -r -- "{\"pidBefore\": \"$before\", \"pidAfter\": \"$(app_pid)\", \"seconds\": $(( EPOCHSECONDS - began )), \"load\": \"$(/usr/sbin/sysctl -n vm.loadavg)\", \"done\": true}" > "$D/meta.json"
}
collect() {
  D=""; local c="$R/collect" f; /bin/mkdir -p "$c/crashes"; : > "$c/crashes.txt"
  # Batty's helpers have the same names as Batty Beta's: the path tells them apart.
  for f in ~/Library/Logs/DiagnosticReports/(Batty|belfry)*.ips(N); do
    [[ "$f" -nt "$R/host/started" ]] && /usr/bin/grep -qE "Batty Beta\.app|belfry-(host-)?beta" "$f" || continue
    print -r -- "${f:t}" >> "$c/crashes.txt"; /bin/cp "$f" "$c/crashes/"
  done
  /bin/cp "$STATE/server.err" "$c/belfry-server.err" 2>/dev/null
  print -r -- '{"done": true}' > "$c/meta.json"
}

STEP_ERRORS=()
if step server start_server; then
  for sc in "${SCENARIOS[@]}"; do
    programs=$(in_use) || fail "can't tell whether Batty Beta is in use"
    [[ -z "$programs" ]] || fail "stopped: somebody uses Batty Beta (${programs[1,120]})"
    step "$sc" run_scenario "$sc" && continue
    STEP_ERRORS+=(--step-error "$sc=$detail")
    [[ "$sc" != "${SCENARIOS[-1]}" ]] || break
    step recover recover "$sc" && continue
    for rest in "${(@)SCENARIOS[${SCENARIOS[(Ie)$sc]}+1,-1]}"; do STEP_ERRORS+=(--step-error "$rest=not started: nothing could be set up again after $sc ($detail)"); done
    break
  done
else
  STEP_ERRORS+=(--step-error "server=$detail")
fi
step collect collect || STEP_ERRORS+=(--step-error "collect=$detail")

judged="$(judge "${STEP_ERRORS[@]}")"; rc=$?
lines=( "${(@f)judged}" )
[[ "${lines[-1]}" == "CHECK REMOTE-BETA: "* ]] || fail "remote-loop-check.py gave no verdict (exit $rc)"
for l in "${(@)lines[1,-2]}"; do log "$l"; done
CHECK_LINE="${lines[-1]}"
log "Results: $R"
exit $rc
