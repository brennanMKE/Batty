# remote-loop-scenarios.zsh — the remote loop's scenarios with a real Belfry
# server (#1251), shared by tools/vm-guest-remote.sh, which runs them in the Tart
# guest, and tools/run-remote-loop-beta.sh, which runs them on this Mac. Sourced,
# never run. It only records; tools/remote-loop-check.py judges.
#
# The caller sets D (the scenario's results folder), STATE (what the scenarios
# share; it holds the pairing code and a client key, so it is never a result),
# STREAM (the app's log, as `log stream --style compact` writes it), CLI, BELFRY,
# HELPER, BUNDLE_ID, AGENT_CONTROL_KEY and RELAY_PORT, and defines:
#   shot               a screenshot into $D, or nothing
#   app_sample <name>  what the app's threads do, as $D/<name>.txt, or nothing
#   app_said           what macOS and the app logged lately, as $D/app-system.log, or nothing
#   app_pid, quit_app, open_real   the app, opened as a user would
#   server_start <test-server arguments...>, server_stop
#                      its ready line goes to $STATE/ready.json, stderr to server.err
#   server_allowed     after the ready line is read: err unless it may be used
#   relay_up, relay_down
#   helpers_start      BattyGateway with BELFRY_CLIENT_HOME=$STATE/client
#   gateway_start      the same as a new job, and nothing else
#   opening <folder>   the name of the folder of a Session about to be opened, so that
#                      it can be found when the run stops before its Tab is known
#   opened <tab>       a Tab that the scenarios opened; its id goes into the file OPENED
# and APP, the app's path, R, the run's results folder, and ABORT, the scenario that
# `--abort` stops half way, or nothing.

tmo() { local s=$1; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' -- "$s" "$@"; }
err() {
  print -r -- "GUEST-ERROR: $*"
  [[ -n "${D:-}" ]] && shot
  # In a cleanup `exit` does nothing here (see exit-lib.zsh), and the caller waits on.
  [[ "${EXIT_BEGUN:-0}" == 0 ]] || exec /bin/sh -c 'exit 3'
  exit 3
}

# record <name> <batty args...>: one call, its output saved. A refusal is an
# answer, not an error; only a call that never returns stops the step, and one that Batty
# didn't get to (exit 13): its main thread took no turn for seconds.
record() {
  local name=$1 rc end first n waited=0; shift
  if [[ -n "${WATCH_APP:-}" && "$1" == (list|tab|session|pane) ]]; then
    save_watched "$name" "$CLI" "$@"; rc=$?
    # The VM has no display, and macOS can wait for one before it draws (#1023). Only that is
    # asked again, once, and noted: exit 13 says that nothing was done. Exit 5 (no answer came
    # back) doesn't, so there only a call that changes nothing is asked again.
    # A poll has one second try for all its calls (`again_left`), and a scenario three, so that
    # an app that is held up over and over still stops the run.
    if (( ${again_left:-1} && $(display_waits) < 3 )) && { (( rc == 13 )) || { (( rc == 5 )) && only_reads "$@"; } } && /usr/bin/python3 -I "$HELPER" display-wait "$D/app-sample-waiting-$name.txt"; then
      (( ! ${+again_left} )) || again_left=0
      first=$name-first
      n=$(display_waits "$name")
      (( ! n )) || first+=-$(( n + 1 ))
      for end in json err rc; do /bin/mv -f "$D/$name.$end" "$D/$first.$end"; done
      /bin/mv -f "$D/app-sample-waiting-$name.txt" "$D/app-sample-waiting-$first.txt"
      print -r -- "$name: batty ${*[1,2]}" >> "$D/display-waits.txt"
      waited=1
      save_watched "$name" "$CLI" "$@"; rc=$?
    fi
  else
    save "$name" "$CLI" "$@"; rc=$?
  fi
  (( rc != 142 )) || err "timeout: batty ${*[1,2]} gave no answer in 45 s ($name)"
  (( rc != 13 )) || { app_sample app-sample; app_said; err "Batty Beta didn't get to \`batty ${*[1,2]}\` in time ($name)"; }
  (( rc != 5 || ! (waited || ${again_left:-1} == 0) )) || { app_sample app-sample; app_said; err "no answer came back to \`batty ${*[1,2]}\`, asked twice ($name)"; }
  return 0
}

# display_waits [<name>]: how many calls, or calls of that name, this scenario asked again.
display_waits() { /bin/cat "$D/display-waits.txt" 2>/dev/null | /usr/bin/grep -c "^${1:-.*}: "; }

# only_reads <batty args...>: whether the call changes nothing. remote-loop-check.py has the same list.
only_reads() { [[ "$1" == list || "${*[1,2]}" == ("session info"|"pane output") ]]; }

# save_watched <name> <command...>: `save` for a call that Batty answers at once. When it
# hasn't after 1 s, app-sample-waiting-<name>.txt says what the app does while the call waits:
# a sample after exit 13 can come too late (#1023).
save_watched() {
  local name=$1 rc watcher
  zmodload zsh/zselect
  /bin/rm -f "$D/sampling" "$D/app-sample-waiting-$name.txt"
  ( zselect -t 100; : > "$D/sampling"; app_sample "app-sample-waiting-$name" ) > /dev/null 2>&1 < /dev/null &
  watcher=$!
  save "$@"; rc=$?
  [[ -e "$D/sampling" ]] || kill "$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  /bin/rm -f "$D/sampling"
  return $rc
}

# timed <name> <batty args...>: `record`, and how long the answer took as <name>-took.json,
# without a sample that was still being written after it.
timed() {
  local name=$1 from=$EPOCHREALTIME; shift
  record "$name" "$@"
  printf '{"seconds": %.3f}\n' $(( answered - from )) > "$D/$name-took.json"
}

# save <name> <command...>: its output and exit code, for anything but `batty`.
save() {
  local name=$1 rc; shift
  tmo 45 "$@" > "$D/$name.json" 2> "$D/$name.err" < /dev/null
  rc=$?
  answered=$EPOCHREALTIME
  print -r -- "$rc" > "$D/$name.rc"
  return $rc
}

# test_json <name> <expression>: whether the Python expression over the saved
# document `d` is true. `t(id)` is that terminal in a `remote list` reply,
# `tabs()` the Tabs in a `list` reply, `want` the variable WANT: a value the app
# gave goes in there, never into the expression.
# A JSON array is `d` as it is.
test_json() {
  /usr/bin/python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    t = lambda i: next((x for x in (d if isinstance(d, list) else d.get("terminals", [])) if x.get("id") == i), {})
    def tabs(n):
        if isinstance(n, dict): return (n.get("tabs") or []) + [x for k, v in n.items() if k != "tabs" for x in tabs(v)]
        return [x for v in n for x in tabs(v)] if isinstance(n, list) else []
    ok = bool(eval(sys.argv[2], {"d": d, "t": t, "tabs": lambda: tabs(d), "want": sys.argv[3]}))
except Exception:
    ok = False
sys.exit(0 if ok else 1)' "$D/$1.json" "$2" "${WANT:-}"
}

# wait_json <secs> <state in words> <name> <expression> <batty args...>:
# repeat the call until the expression holds. The last answer stays saved.
wait_json() {
  local deadline=$(( SECONDS + $1 )) state=$2 name=$3 expr=$4 again_left=1; shift 4
  while :; do
    record "$name" "$@"
    test_json "$name" "$expr" && return 0
    (( SECONDS < deadline )) || err "timeout: $state"
    sleep 1
  done
}

field() { /usr/bin/python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")
except Exception: print("")' "$D/$1.json" "$2"; }

allow_agents() { /usr/bin/defaults write "$BUNDLE_ID" "$AGENT_CONTROL_KEY" -bool YES || err "defaults write"; }


record_belfry() { local name=$1; shift; BELFRY_SOCKET="$(state socket)" save "$name" "$BELFRY" "$@"; return 0; }
state() { /bin/cat "$STATE/$1" 2>/dev/null; }
keep() { print -r -- "$2" > "$STATE/$1"; }

wait_for() {  # wait_for <secs> <state in words> <command...>
  local deadline=$(( SECONDS + $1 )) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do (( SECONDS < deadline )) || err "timeout: $what"; sleep 0.5; done
}

# The run's own test server and nothing else, by its command line: a new one, or one that
# was started again on the home that this run noted.
is_test_server() {
  local command=$(/bin/ps -wwo command= -p "$1") home=$(state home)
  [[ "$command" == *" test-server --json --instance test-loop-"* ]] || [[ -n "$home" && "$command" == *" test-server --json --restart $home" ]]
}
# The ready line without the pairing codes.
save_ready() {
  /usr/bin/python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1])); d.pop("pairingCode"); d.pop("pairingCodes", None); print(json.dumps(d))' "$STATE/ready.json" > "$D/$1.json"
}
ready_field() { /usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$STATE/ready.json" "$1"; }
# server_ready <name> [<home>]: the server that was just started serves and may be used. Its
# ready line is saved as <name>.json. With <home> it has to be the one that was there before.
server_ready() {
  local f deadline=$(( SECONDS + 30 ))
  until /usr/bin/grep -q '}$' "$STATE/ready.json" 2>/dev/null; do
    (( SECONDS < deadline )) || err "timeout: the test server is ready${2:+ again ($(/usr/bin/tail -1 "$STATE/server.err" 2>/dev/null | /usr/bin/cut -c 1-200))}"
    sleep 0.5
  done
  [[ -z "${2:-}" || "$(ready_field home)" == "$2" ]] || err "refusing: the server that was started again has another folder"
  for f in address port pin socket pid home pairingCode; do keep $f "$(ready_field $f)"; done
  save_ready "$1"
  server_allowed
}
# The folder of a server that was killed stays, with the server's key in it.
drop_home() { local home=$(state home); [[ -z "$home" ]] || /usr/bin/python3 -I "$HELPER" home "$home" "$(state socket)"; }

# restart_offered: whether the run's server can be started again on its home. Belfry can since
# 0.4.4. If not, nothing is touched, and remote-loop-check.py lists the scenario as not run.
restart_offered() {
  save_ready ready-before
  test_json ready-before "'testServer.restart' in (d.get('capabilities') or [])" && return 0
  print -r -- "this Belfry can't start its test server again on its home (no testServer.restart, which came with 0.4.4)" > "$D/not-run.txt"
  return 1
}
# server_restart <n>: the run's server ends as in a crash and is started again on its home, with
# its key, address, pairings and data and without its terminals. The relay stays. KILL and not
# --keep-home, so that the normal stop at the end still deletes the home. Whoever stops in
# between leaves the home that is noted, and drop_home removes it.
server_restart() {
  local pid=$(state pid) home=$(state home)
  server_allowed
  [[ "$pid" == <-> && -n "$home" ]] && is_test_server "$pid" || err "refusing: that isn't this run's own test server"
  kill -KILL "$pid" || err "SIGKILL"
  wait_for 20 "the server has ended" terminal_ended "$pid"
  server_stop
  /bin/rm -f "$STATE/ready.json"
  server_start --json --restart "$home"
  server_ready "ready-$1" "$home"
}
# server_left: stops the run's server in the usual way, and saves whether its home is gone.
server_left() {
  local home=$(state home)
  server_stop
  print -r -- "{\"home\": $([[ -e "$home" ]] && print true || print false)}" > "$D/left.json"
}

# real_server <kind> [<test-server arguments>...]: a new server in a home of its
# own, paired through the relay into a new client folder, and Batty Beta open with it.
real_server() {
  local kind=$1; shift
  quit_app
  relay_down
  server_stop
  drop_home || err "the folder of the server before this one can't be removed"
  /bin/rm -rf "$STATE"
  /bin/mkdir -m 700 -p "$STATE" "$STATE/client" "$STATE/terminals"
  server_start --json --instance "test-loop-$kind" "$@"
  server_ready ready
  relay_up
  print -r -- "$(state pairingCode)" | BELFRY_CLIENT_HOME="$STATE/client" tmo 40 "$BELFRY" hosts pair "127.0.0.1:$RELAY_PORT" --pin - --key-pin "$(state pin)" --json \
    > "$D/pair.json" 2> "$D/pair.err" || err "pairing with the test server failed: $(/usr/bin/tail -1 "$D/pair.err")"
  helpers_start
  allow_agents
  open_real
  wait_json 40 "Batty Beta lists the test server" servers "d.get('servers')" remote servers --json
  WANT="$(state pin)" test_json servers "[s['pin'] for s in d['servers']] == [want]" || err "Batty Beta knows another server than the one this run started"
  keep kind "$kind"
}

# --- The terminal program (remote-loop-helper.py) ----------------------------

tell() {  # tell <name> <folder> <command> [args...]: its answer is saved as <name>.json
  local name=$1 folder=$2; shift 2
  tmo 95 /usr/bin/python3 -I "$HELPER" tell "$folder" 85 "$@" > "$D/$name.json" 2> "$D/$name.err" || err "$(/usr/bin/tail -1 "$D/$name.err")"
}
said() { state "said-${1:t}"; }
say() {  # say <folder> <how many>: prints the next numbered lines
  local first=$(( $(said "$1") + 1 )) last=$(( $(said "$1") + $2 ))
  tell say "$1" lines $first $last
  keep "said-${1:t}" $last
}
# The Tab's own screen, read from the app.
wait_screen() {  # wait_screen <name> <tab> <folder>
  wait_json 60 "the Tab shows line $(said "$3")" "$1" "'loop-$(said "$3")' in d.get('lines', [])" pane output --tab "$2" --json
}
probe() {  # probe <folder>: what the client in control answers and what it sent unasked
  tell cursor "$1" cursor
  tell stray "$1" stray
  print -r -- "{\"lines\": $(said "$1")}" > "$D/said.json"
}

# What the app says about one terminal, from its log. `since` is where the scenario began.
mark() { since=$(/usr/bin/stat -f %z "$STREAM" 2>/dev/null || print 0); }
events() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" 2>/dev/null | /usr/bin/grep -aF "terminal $1 "; }
event_seen() { events "$1" | /usr/bin/grep -aqE "$2"; }
wait_event() { wait_for "$1" "$2" event_seen "$3" "$4"; }
terminal_ended() { ! kill -0 "$1" 2>/dev/null; }

# new_terminal <name> [<pane>]: `remote open` with the terminal program. Sets term, tab and dir.
new_terminal() {
  local deadline=$(( SECONDS + 90 ))
  dir="$STATE/terminals/$1"
  /bin/mkdir -p "$dir/in" "$dir/work"
  # A limit refuses before anything is made, so only that is asked again.
  while record open remote open ${2:+--pane} ${2:-} --cwd "$dir/work" --json -- /usr/bin/python3 -I "$HELPER" terminal "$dir"
        test_json open 'd["error"]["category"] == "limitReached"'; do
    (( SECONDS < deadline )) || err "timeout: the server's limits allow a new terminal"
    sleep 2
  done
  term=$(field open terminalID); tab=$(field open tabID)
  [[ -n "$term" && -n "$tab" ]] || return 1
  opened "$tab"
  wait_for 30 "the program in the remote terminal runs" test -s "$dir/info.json"
  keep "said-$1" 0
}

# Alone, a scenario makes its own terminal; after another one it goes on in that one.
main_terminal() {
  term=$(state term); tab=$(state tab); dir=$(state dir)
  if [[ -n "$term" ]]; then
    record open-before remote list --json
    WANT="$term $tab" test_json open-before "[t(want.split()[0]).get(k) for k in ('controlledHere', 'openTabID', 'state')] == [True, want.split()[1], 'running']" && return 0
  fi
  new_terminal "main-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  say "$dir" 2
  wait_screen started "$tab" "$dir"
  keep term "$term"; keep tab "$tab"; keep dir "$dir"
}

# The app's own word, from its log, that the Tab has drawn its terminal. It comes
# before `wait_screen`, which can't tell a Tab that never draws from a lost line.
wait_drawn() {  # wait_drawn [<terminal>]
  wait_event 60 "the Tab has drawn its terminal" "${1:-$term}" 'shown on the stream it listened on|live as [a-z]+ \((rebuild|append|gap)'
}

wait_mine() {  # wait_mine <secs> <name>: the Tab controls the terminal again
  WANT=$term wait_json $1 "the Tab controls its terminal again" "$2" "t(want).get('controlledHere') is True and t(want).get('openTabID')" remote list --json
}

# --- Requests from the program in the terminal (#1051, #1047) -------------------
#
# Nobody clicks here.

# inside <name> <folder> <batty args...>: `batty` run by that terminal's program.
inside() { local name=$1 folder=$2; shift 2; tell "$name" "$folder" run "$CLI" "$@"; }

# What Belfry knows about the terminal's requests: `info --json`, key clientRequests.
wait_server() {  # wait_server <secs> <state in words> <name> <terminal> <expression>
  local deadline=$(( SECONDS + $1 )) what=$2 name=$3 id=$4 expr=$5
  while :; do
    record_belfry "$name" info "$id" --json
    test_json "$name" "$expr" && return 0
    (( SECONDS < deadline )) || err "timeout: $what"
    sleep 0.5
  done
}
# The color of the Remote Terminals button: the app logs it after a refresh that changed it.
icon_lines() { /usr/bin/grep -aF 'RemoteTerminalRegistry] icon: '; }
# await_icon <secs> <state>: the button shows <state> by now, seen from icon_from on.
# A state that doesn't come is an answer, for the checker.
await_icon() {
  local deadline=$(( SECONDS + $1 ))
  until /usr/bin/tail -c "+$(( icon_from + 1 ))" "$STREAM" | icon_lines | /usr/bin/grep -qF "$2"; do (( SECONDS < deadline )) || return 0; sleep 0.5; done
}
icon_mark() { icon_from=$(/usr/bin/stat -f %z "$STREAM" 2>/dev/null || print 0); }
# asks <name> <question|none>: the program in $child_dir asks for the user, or stops asking.
asks() { icon_mark; tell "$1" "$child_dir" run "$BELFRY" attention --level "$2"; }
# Every change of the button in this scenario, and the state it found.
save_icon() {
  /usr/bin/head -c "$since" "$STREAM" | icon_lines | /usr/bin/tail -1 > "$D/icon-before.txt"
  /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | icon_lines > "$D/icon.txt"
}
# creating <command...>: a `belfry-beta create` saved as created.json. The scenarios before
# may have used up the server's creates, so its rate limit is waited out, for the seconds it
# names and a minute in all. Any other refusal, and one that lasts, stays the answer.
creating() {
  local deadline=$(( SECONDS + 60 )) secs
  while "$@"; secs=$(/usr/bin/python3 -I "$HELPER" retry-after "$D/created.json") || err "nothing says how the create ended"; [[ -n "$secs" ]]; do
    (( SECONDS + secs <= deadline )) || return 0
    sleep "$secs"
  done
}
# make_child <name>: a terminal that the one in $dir makes as its parent, listed by the app.
# Sets child and child_dir; child is empty when none was made.
make_child() {
  child_dir="$STATE/terminals/$1-$EPOCHSECONDS"
  /bin/mkdir -p "$child_dir/in" "$child_dir/work"
  creating tell created "$dir" run "$BELFRY" create --as-parent --json --cwd "$child_dir/work" -- /usr/bin/python3 -I "$HELPER" terminal "$child_dir"
  child=$(/usr/bin/python3 -I -c 'import json,sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])["id"])
except Exception: print("")' "$D/created.json")
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"child\": \"$child\"}" > "$D/ids.json"
  [[ -n "$child" ]] || return 1
  wait_for 30 "the program in the new terminal runs" test -s "$child_dir/info.json"
  keep "said-${child_dir:t}" 0
  WANT=$child wait_json 30 "Batty Beta lists the new terminal" listed "t(want)" remote list --json
}
drop_child() {
  record terminated-child remote terminate "$child" --json
  wait_for 20 "the new terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$child_dir/info.json")"
}
answered() {  # answered <secs> <name>: the command that `tell … start` began has ended; its answer is <name>.json
  wait_for $1 "the program's '$2' ended" test -s "$dir/started/$2.json"
  /bin/cp "$dir/started/$2.json" "$D/$2.json"
}
# Only the app's own word that the terminal has no Tab, since the server hears of it later.
wait_detached() { WANT=$term wait_json 20 "nobody controls the terminal" "$1" "t(want).get('controlled') is False and not t(want).get('openTabID')" remote list --json; }
drop_terminal() {
  record terminated remote terminate "$term" --json
  wait_for 20 "the terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$dir/info.json")"
}

# --- Quitting and opening again quickly (#1327) ----------------------------------

# helper_log <name>: what the app and its Remote Terminals helper logged since `mark`, once the
# app has said which helper it reached. If it doesn't, that is an answer, for the checker.
helper_lines() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aE ':Gateway(Client|Main|Service)\] '; }
helper_log() {
  local deadline=$(( SECONDS + 10 ))
  until helper_lines | /usr/bin/grep -qF 'connected to the Remote Terminals helper pid='; do (( SECONDS < deadline )) || break; sleep 0.5; done
  helper_lines > "$D/$1.txt"
}

# launchd starts a job at most once in 10 s. A helper that ended with the app, a few seconds
# after its start, would be missing for the app that is opened next.
relaunch_quick() {
  main_terminal
  record before list --json
  record_belfry server-before list --json
  /bin/cp "$dir/info.json" "$D/info.json"
  quit_app
  # The next open starts it.
  gateway_start
  mark
  open_real
  wait_mine 60 first
  helper_log helper-first
  quit_app
  mark
  open_real
  # Longer than it took without the fix, so that the checker says what went wrong.
  WANT=$term unshown_until 75 remote "t(want).get('controlledHere') is True and t(want).get('openTabID')" record remote list --json
  helper_log helper-again
  say "$dir" 1
  wait_screen screen "$tab" "$dir"
  probe "$dir"
  record after list --json
  record_belfry server-after list --json
}

# --- Tabs that nobody has looked at since a relaunch (#1253) ---------------------
#
# Belfry's own word counts for who controls a terminal and what grid it has. A state
# that doesn't come is the result here, so these waits end quietly.

unshown_until() {  # unshown_until <secs> <name> <expression> <record function> <args...>
  local deadline=$(( SECONDS + $1 )) name=$2 expr=$3 how=$4 again_left=1; shift 4
  while :; do
    "$how" "$name" "$@"
    test_json "$name" "$expr" && return 0
    (( SECONDS < deadline )) || return 1
    sleep 1
  done
}

# A new Session with a Tab of this Mac in front, so a relaunch shows that one and not
# the terminal's. `batty new` would bring the app forward; its URL doesn't. Sets front_tab.
session_in_front() {
  local folder="$STATE/terminals/front-$EPOCHSECONDS"
  /bin/mkdir -p "$folder"
  opening "${folder:t}"
  tmo 30 /usr/bin/open -g -a "$APP" "batty://session?path=$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$folder")" || err "open of a second Session failed"
  WANT=${folder:t} wait_json 30 "a second Session is in front" front \
    "[s for w in d['windows'] for s in w['sessions'] if s['id'] == w['selectedSessionID'] and s['path'].endswith('/' + want)]" list --json
  front_tab=$(/usr/bin/python3 -I "$HELPER" session-tab "$D/front.json" "${folder:t}")
  [[ -n "$front_tab" ]] || err "the second Session has no Tab"
  opened "$front_tab"
}
unshown_front() {
  session_in_front
  /usr/bin/python3 -I -c 'import json, sys
tree, front, tab, terminal = json.load(open(sys.argv[1])), *sys.argv[2:]
of = {one: s["id"] for w in tree["windows"] for s in w["sessions"] for one in (front, tab) if one in json.dumps(s["root"])}
print(json.dumps({"front": of[front], "session": of[tab], "frontTab": front, "terminal": terminal, "tab": tab}))' "$D/front.json" "$front_tab" "$tab" "$term" > "$D/ids.json" \
    || err "the terminal's Tab and the one in front can't be found"
}

# Shows the terminal's Tab: closes the Session in front of it.
unshown_show() {
  local home=$(field ids session)
  record close tab close --tab "$front_tab" --json
  record shown list --json
  WANT=$home test_json shown "want in [w.get('selectedSessionID') for w in d['windows']]" || record focus session focus "$home"
}

# What the terminal's program rings with while nobody looks.
unshown_alerts() {
  say "$dir" 1
  tell alert "$dir" alert "loop needs you"
  WANT=$tab unshown_until 20 bells "[e for e in d['entries'] if e.get('tabID') == want and e.get('source') == 'osc']" record bell list --json
}

# One `pane split --wait --notify`, left running; <dir>/started/waited.json gets its answer.
# created.json is that answer when the split was refused, for `creating`.
start_split_wait() {
  /bin/rm -f "$dir/started/waited.json"
  tell waited-started "$dir" start waited "$CLI" pane split --vertical --cwd "$split_dir" --command "./run.sh bell" --wait --notify --json
  wait_for 40 "the command in the new Pane runs, or the split was refused" test -e "$split_dir/bell.ran" -o -s "$dir/started/waited.json"
  if [[ -e "$split_dir/bell.ran" ]]; then print -r -- '{"exit": 0, "stdout": "", "stderr": ""}' > "$D/created.json"
  else /bin/cp "$dir/started/waited.json" "$D/created.json"; fi
}
split_wait() {
  local front_tab split_dir late late_tab split split_tab one
  new_terminal "split-waiting-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  split_dir="$STATE/terminals/split-wait-$EPOCHSECONDS"
  /bin/mkdir -p "$split_dir"
  # Each says that it runs, then waits for the scenario, two minutes at most.
  print -r -- '#!/bin/sh
echo "loop-$1-started"
: > "$1.ran"
n=0; until test -e "$1.go" || test $n -ge 600; do sleep 0.2; n=$((n + 1)); done
echo "loop-$1-ended"
exit 3' > "$split_dir/run.sh"
  /bin/chmod 700 "$split_dir/run.sh"
  record before list --json
  # The wait ends before the command, which runs on.
  creating tell created "$dir" run "$CLI" pane split --cwd "$split_dir" --command "./run.sh late" --wait --timeout 2 --json
  /bin/mv "$D/created.json" "$D/timed-out.json"
  late=$(split_id timed-out)
  [[ -n "$late" ]] || return 0
  inside running "$dir" pane state --pane "$late" --json
  wait_for 30 "the first command runs" test -e "$split_dir/late.ran"
  inside output-running "$dir" pane output --pane "$late" --json
  creating start_split_wait
  record during-remote remote list --json
  read -r split split_tab late_tab <<< "$(LATE=$late /usr/bin/python3 -I -c 'import json,os,sys
rows = lambda name: json.load(open(f"{sys.argv[1]}/{name}.json"))
known, late = set(json.dumps(rows("mine"))[1:-1].split(chr(34))), os.environ["LATE"]
tabs = {t["id"]: t["openTabID"] for t in rows("during-remote")["terminals"] if t.get("openTabID")}
new = [i for i in tabs if i not in known and i != late]
print(*(new[0], tabs[new[0]]) if len(new) == 1 else ("-", "-"), tabs.get(late, "-"))' "$D")"
  split=${split:--} split_tab=${split_tab:--} late_tab=${late_tab:--}
  for one in "$split_tab" "$late_tab"; do [[ "$one" == - ]] || opened "$one"; done
  record during list --json
  # Nothing rings in a Tab that somebody may be looking at.
  unshown_front
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"split\": \"$split\", \"splitTab\": \"$split_tab\", \"late\": \"$late\", \"lateTab\": \"$late_tab\"}" > "$D/ids.json"
  : > "$split_dir/bell.go"
  answered 30 waited
  WANT=$split_tab unshown_until 20 ringing "[e for e in d['entries'] if e.get('tabID') == want]" record bell list --json
  : > "$split_dir/late.go"
  inside late-waited "$dir" pane wait --pane "$late" --timeout 60 --json
  inside output-ended "$dir" pane output --tab "$late" --json
  record bells bell list --json
  record after list --json
  record close-front tab close --tab "$front_tab" --json
  [[ "$split_tab" == - ]] || record close-split tab close --tab "$split_tab" --json
  [[ "$late_tab" == - ]] || record close-late tab close --tab "$late_tab" --json
  [[ "$split" == - ]] || record terminated-split remote terminate "$split" --json
  record terminated-late remote terminate "$late" --json
  drop_terminal
}
# Two Tabs in the asking Tab's Pane, the second in the background: its command has to run although
# nobody looks at it.
tab_new() {
  local tabs_dir front back front_tab back_tab one deadline
  new_terminal "tab-new-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  tabs_dir="$STATE/terminals/tab-new-in-$EPOCHSECONDS"
  /bin/mkdir -p "$tabs_dir"
  # It says that it runs, then waits for the scenario, two minutes at most.
  print -r -- '#!/bin/sh
: > "$1.ran"
n=0; until test -e go || test $n -ge 600; do sleep 0.2; n=$((n + 1)); done
exit "$2"' > "$tabs_dir/run.sh"
  /bin/chmod 700 "$tabs_dir/run.sh"
  record before list --json
  creating tell created "$dir" run "$CLI" tab new --cwd "$tabs_dir" --command "./run.sh front 5" --json
  /bin/cp "$D/created.json" "$D/front.json"
  front=$(split_id front)
  [[ -n "$front" ]] || return 0
  wait_for 30 "the command in the new Tab runs" test -e "$tabs_dir/front.ran"
  record selected list --json
  creating tell created "$dir" run "$CLI" tab new --background --cwd "$tabs_dir" --command "./run.sh back 6" --json
  /bin/mv "$D/created.json" "$D/back.json"
  back=$(split_id back)
  # Whether it runs is a result here, so this wait ends quietly.
  deadline=$(( SECONDS + 30 ))
  until [[ -z "$back" || -e "$tabs_dir/back.ran" ]] || (( SECONDS >= deadline )); do sleep 0.5; done
  print -r -- "{\"back\": $([[ -e "$tabs_dir/back.ran" ]] && print true || print false)}" > "$D/ran.json"
  record during list --json
  record during-remote remote list --json
  read -r front_tab back_tab <<< "$(FRONT=$front BACK=$back /usr/bin/python3 -I -c 'import json,os,sys
tabs = {t["id"]: t.get("openTabID") for t in json.load(open(sys.argv[1]))["terminals"]}
print(*(tabs.get(os.environ[one]) or "-" for one in ("FRONT", "BACK")))' "$D/during-remote.json")"
  for one in "$front_tab" "$back_tab"; do [[ "$one" == - ]] || opened "$one"; done
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"front\": \"$front\", \"frontTab\": \"$front_tab\", \"back\": \"$back\", \"backTab\": \"$back_tab\"}" > "$D/ids.json"
  record bells bell list --json
  : > "$tabs_dir/go"
  inside front-waited "$dir" pane wait --tab "$front" --timeout 60 --json
  [[ -z "$back" ]] || inside back-waited "$dir" pane wait --tab "$back" --timeout 60 --json
  record after list --json
  if [[ -n "$back" ]]; then
    inside closed "$dir" tab close --tab "$back" --json
    record left list --json
  fi
  [[ "$front_tab" == - ]] || record close-front tab close --tab "$front_tab" --json
  record terminated-front remote terminate "$front" --json
  [[ -z "$back" ]] || record terminated-back remote terminate "$back" --json
  drop_terminal
}
# A view of the server beside the asking Tab. Nobody clicks, and the focus stays.
view_pane() {
  local view_dir view
  new_terminal "view-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  view_dir="$STATE/terminals/view-in-$EPOCHSECONDS"
  /bin/mkdir -p "$view_dir"
  record before list --json
  creating tell created "$dir" run "$CLI" pane split --view git-status --path "$view_dir" --json
  view=$(split_id created)
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"view\": \"$view\"}" > "$D/ids.json"
  if [[ -n "$view" ]]; then
    record during list --json
    inside again "$dir" pane split --view git-status --unique --json
    record still list --json
    record bells bell list --json
    inside state "$dir" pane state --pane "$view" --json
    inside closed "$dir" pane close --pane "$view" --json
    record left list --json
    # A view has no Tab for the runner to close, so none is left behind here.
    tmo 20 "$CLI" pane close --pane "$view" --json < /dev/null > /dev/null 2>&1
  fi
  record close tab close --tab "$tab" --json
  drop_terminal
}
tab_of() {  # tab_of <terminal> <name>: the Tab that shows it in the `remote list` of that name, or -
  MADE=$1 /usr/bin/python3 -I -c 'import json,os,sys
tabs = {t["id"]: t.get("openTabID") for t in json.load(open(sys.argv[1]))["terminals"]}
print(tabs.get(os.environ["MADE"]) or "-")' "$D/$2.json"
}

# Closes from the asking terminal. A Tab named by Batty's own id isn't one that `tab new` printed, so
# closing it only disconnects. `--self` works if no other computer's terminal would get the keys.
closing() {
  local made made_tab home
  new_terminal "closes-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  creating tell created "$dir" run "$CLI" tab new --command "sleep 200" --json
  made=$(split_id created)
  [[ -n "$made" ]] || return 0
  record before list --json
  record during-remote remote list --json
  made_tab=$(tab_of "$made" during-remote)
  [[ "$made_tab" != - ]] || return 0
  opened "$made_tab"
  home=$(TAB=$tab /usr/bin/python3 -I -c 'import json,os,sys
def panes(node):
    if isinstance(node, list): return [p for one in node for p in panes(one)]
    if not isinstance(node, dict): return []
    return [node] if "tabs" in node else [p for one in node.values() for p in panes(one)]
for window in json.load(open(sys.argv[1]))["windows"]:
    for session in window["sessions"]:
        ids = [t["id"] for p in panes(session["root"]) for t in p["tabs"]]
        if os.environ["TAB"] in ids: print(next((i for i in ids if i not in sys.argv[2:]), ""))' "$D/before.json" "$tab" "$made_tab")
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"made\": \"$made\", \"madeTab\": \"$made_tab\", \"home\": \"$home\"}" > "$D/ids.json"
  [[ -z "$home" ]] || inside local "$dir" tab close --tab "$home" --force --json
  inside unknown "$dir" tab close --tab "$(/usr/bin/uuidgen)" --json
  [[ -z "$home" ]] || inside mixed "$dir" session close --self --force --json
  record still list --json
  inside own "$dir" tab close --self --json
  record after-own list --json
  record_belfry own-on-server info "$term" --json
  [[ -z "$(TAB=$tab /usr/bin/python3 -I -c 'import os,sys; print("there" if os.environ["TAB"] in open(sys.argv[1]).read() else "")' "$D/after-own.json")" ]] || {
    inside other "$dir" tab close --tab "$made_tab" --json
    record_belfry other-on-server info "$made" --json
  }
  record left list --json
  record bells bell list --json
  record terminated-made remote terminate "$made" --json
  drop_terminal
}
# A Session whose only Tab is the asking one, behind another Session, closes itself. The run makes
# both Sessions, so no Tab of the user's is in them.
closing_session() {
  local front_tab first pane
  session_in_front
  first=$front_tab
  pane=$(TAB=$first /usr/bin/python3 -I -c 'import json,os,sys
def panes(node):
    if isinstance(node, list): return [p for one in node for p in panes(one)]
    if not isinstance(node, dict): return []
    return [node] if "tabs" in node else [p for one in node.values() for p in panes(one)]
print(next((p["id"] for p in panes(json.load(open(sys.argv[1]))["windows"]) if os.environ["TAB"] in [t["id"] for t in p["tabs"]]), ""))' "$D/front.json")
  [[ -n "$pane" ]] || err "the new Session has no Pane"
  new_terminal "closes-session-$EPOCHSECONDS" "$pane" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  # The folder of the next Session has the second in its name.
  sleep 1
  session_in_front
  record emptied tab close --tab "$first" --json
  record session-before list --json
  print -r -- "{\"session\": \"$(field open sessionID)\", \"tab\": \"$tab\"}" > "$D/session-ids.json"
  inside session-closed "$dir" session close --self --json
  record session-left list --json
  record_belfry session-on-server info "$term" --json
  record closed-front tab close --tab "$front_tab" --json
  drop_terminal
}

# The Bell Feed from the asking terminal: a row of its own new Tab behind the others, read and cleared.
own_bells() {
  local made made_tab
  new_terminal "bells-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  creating tell created "$dir" run "$CLI" tab new --background --command "sleep 200" --json
  made=$(split_id created)
  [[ -n "$made" ]] || return 0
  record during-remote remote list --json
  made_tab=$(tab_of "$made" during-remote)
  [[ "$made_tab" != - ]] || return 0
  opened "$made_tab"
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"made\": \"$made\", \"madeTab\": \"$made_tab\"}" > "$D/ids.json"
  inside notify "$dir" notify --tab "$made_tab" --title "Remote loop" --body "first row" --json
  inside listed "$dir" bell list --json
  record all bell list --json
  record during list --json
  inside other-session "$dir" bell list --session "$(/usr/bin/uuidgen)" --json
  inside cleared "$dir" bell clear --tab "$made_tab" --json
  record after-clear bell list --json
  inside notify-again "$dir" notify --tab "$made_tab" --title "Remote loop" --body "second row" --json
  record before-jump list --json
  inside jump "$dir" bell jump --json
  record after-jump list --json
  # Its command still runs.
  inside closed "$dir" tab close --tab "$made" --force --json
  record close tab close --tab "$tab" --json
  drop_terminal
}

# A Session with a shell of the server, made and closed from the asking terminal.
new_session() {
  local work_dir made made_tab
  new_terminal "session-new-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  work_dir="$STATE/terminals/session-in-$EPOCHSECONDS"
  /bin/mkdir -p "$work_dir"
  record before list --json
  inside no-wait "$dir" new "$work_dir" --no-wait
  creating tell created "$dir" run "$CLI" new "$work_dir" --json
  made=$(split_id created)
  [[ -n "$made" ]] || return 0
  record during list --json
  # Whether it is controlled is a result here, so this wait ends quietly.
  WANT=$made unshown_until 20 during-remote "t(want).get('controlledHere')" record remote list --json || :
  made_tab=$(tab_of "$made" during-remote)
  [[ "$made_tab" == - ]] || opened "$made_tab"
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"made\": \"$made\", \"madeTab\": \"$made_tab\", \"folder\": \"$work_dir\"}" > "$D/ids.json"
  record_belfry on-server info "$made" --json
  record bells bell list --json
  inside closed "$dir" tab close --tab "$made" --json
  record left list --json
  record close tab close --tab "$tab" --json
  drop_terminal
}
# Two Panes, the second beside the first, which are hidden, shown and focused from the asking terminal.
# Whether the focus may move depends on where it is, so the checker takes either answer if it is true.
focus_panes() {
  local first second first_tab second_tab one
  new_terminal "focus-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  record before list --json
  creating tell created "$dir" run "$CLI" pane split --horizontal --command "sleep 200" --json
  /bin/cp "$D/created.json" "$D/first.json"
  first=$(split_id first)
  [[ -n "$first" ]] || return 0
  creating tell created "$dir" run "$CLI" pane split --vertical --pane "$first" --command "sleep 200" --json
  /bin/cp "$D/created.json" "$D/second.json"
  second=$(split_id second)
  creating tell created "$dir" run "$CLI" pane split --pane "$(/usr/bin/uuidgen)" --command "sleep 200" --json
  /bin/mv "$D/created.json" "$D/unknown.json"
  record during list --json
  record during-remote remote list --json
  read -r first_tab second_tab <<< "$(FIRST=$first SECOND=$second /usr/bin/python3 -I -c 'import json,os,sys
tabs = {t["id"]: t.get("openTabID") for t in json.load(open(sys.argv[1]))["terminals"]}
print(*(tabs.get(os.environ[one]) or "-" for one in ("FIRST", "SECOND")))' "$D/during-remote.json")"
  for one in "$first_tab" "$second_tab"; do [[ "$one" == - ]] || opened "$one"; done
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"first\": \"$first\", \"firstTab\": \"$first_tab\", \"second\": \"$second\", \"secondTab\": \"$second_tab\"}" > "$D/ids.json"
  inside hide "$dir" pane hide --pane "$first"
  record hidden list --json
  inside show "$dir" pane show "$first"
  record shown list --json
  inside focus "$dir" pane focus "$first"
  record focused list --json
  inside focus-unknown "$dir" pane focus "$(/usr/bin/uuidgen)"
  record bells bell list --json
  [[ -z "$second" ]] || inside closed-second "$dir" pane close --pane "$second" --force --json
  inside closed-first "$dir" pane close --pane "$first" --force --json
  record left list --json
  record close tab close --tab "$tab" --json
  drop_terminal
}
# A terminal that another program started, shown while a Session of this Mac is in front: its Tab
# comes to the front, twice, and the second time it is there already. The loop sends no keys;
# RemoteRequestTests checks where they go.
terminal_show_front() {
  local front_tab first_front
  mark
  new_terminal "fronting-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  make_child fronted || return 0
  say "$child_dir" 2
  session_in_front
  first_front=$front_tab
  record before list --json
  inside shown "$dir" terminal show "$child" --json
  record during list --json
  WANT=$child unshown_until 20 during-remote "t(want).get('controlledHere')" record remote list --json || :
  child_tab=$(entry_tab shown)
  if [[ -n "$child_tab" ]]; then
    opened "$child_tab"
    # `pane output` doesn't read a Tab that was shown for a program. Its own terminal says instead
    # where the cursor is, which it knows only after it drew the lines.
    wait_drawn "$child"
    probe "$child_dir"
  fi
  # The folder of the next Session has the second in its name.
  sleep 1
  session_in_front
  record again-before list --json
  inside again "$dir" terminal show "$child" --json
  record again-during list --json
  record bells bell list --json
  record close-front tab close --tab "$front_tab" --json
  record close-earlier tab close --tab "$first_front" --json
  [[ -z "$child_tab" ]] || record close-child tab close --tab "$child_tab" --json
  drop_child
  drop_terminal
}
entry_tab() {  # entry_tab <name>: the Tab that the answer of `terminal show --json` opened
  /usr/bin/python3 -I -c 'import json,sys
try: print(next(t["tabID"] for t in json.loads(json.load(open(sys.argv[1]))["stdout"])["terminals"] if t["state"] == "opened"))
except Exception: print("")' "$D/$1.json"
}
# --- Servers without a Batty on the server (#0992) -------------------------------
#
# Without --open and --tailnet nothing asks Tailscale, so this Mac's mappings aren't touched.

# page <name> <port>: whether something serves the scenario's page there.
page() {
  local text
  text=$(/usr/bin/curl -s --noproxy '*' --max-time 5 "http://127.0.0.1:$2/")
  print -r -- "{\"answers\": $([[ $? == 0 ]] && print true || print false), \"isOurs\": $([[ "$text" == *loop-page* ]] && print true || print false)}" > "$D/$1.json"
}

dev_servers() {
  local folder port serve_port served started one
  new_terminal "servers-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  folder="$STATE/terminals/servers-in-$EPOCHSECONDS"
  /bin/mkdir -p "$folder/site"
  print -r -- '<p>loop-page</p>' > "$folder/site/index.html"
  /bin/ln -s /etc/hosts "$folder/site/outside.txt"
  port=$(/usr/bin/python3 -I -c 'import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  record before list --json
  creating tell created "$dir" run "$CLI" server serve "$folder/site" --engine builtin --wait --timeout 30 --json
  /bin/cp "$D/created.json" "$D/served.json"
  served=$(server_field served serverID); serve_port=$(server_field served port)
  [[ -n "$served" ]] || return 0
  creating tell created "$dir" run "$CLI" server start --port "$port" --name loop-dev --cwd "$folder/site" --wait --timeout 30 --json -- /usr/bin/python3 -I -m http.server --bind 127.0.0.1 "$port"
  /bin/mv "$D/created.json" "$D/started.json"
  started=$(server_field started serverID)
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"served\": \"$served\", \"servePort\": ${serve_port:-0}, \"started\": \"$started\", \"port\": $port}" > "$D/ids.json"
  record shown-remote remote list --json
  # Noted, so that the runner closes them when the scenario stops half-way.
  for one in "$served" "$started"; do
    one=$(tab_of "$one" shown-remote)
    [[ "$one" == - ]] || opened "$one"
  done
  page page-served "$serve_port"
  page page-started "$port"
  print -r -- "{\"status\": \"$(/usr/bin/curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$serve_port/outside.txt")\"}" > "$D/outside.json"
  inside again "$dir" server serve "$folder/site" --json
  inside taken "$dir" server start --port "$port" --json -- true
  inside listed "$dir" server list --json
  inside waited "$dir" server wait --name loop-dev --timeout 20 --json
  record during list --json
  record during-remote remote list --json
  inside stopped-started "$dir" server stop --port "$port" --json
  inside stopped-served "$dir" server stop "$served" --json
  page gone-served "$serve_port"
  page gone-started "$port"
  inside listed-after "$dir" server list --json
  record bells bell list --json
  record left list --json
  record close tab close --tab "$tab" --json
  drop_terminal
}
server_field() {  # server_field <name> <key>: from the answer of `server serve --json` or `server start --json`
  /usr/bin/python3 -I -c 'import json,sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])[sys.argv[2]])
except Exception: print("")' "$D/$1.json" "$2"
}

split_id() {  # split_id <name>: the id in the answer of `pane split --json` or `tab new --json`
  /usr/bin/python3 -I -c 'import json,sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])["paneID"])
except Exception: print("")' "$D/$1.json"
}

unshown() {
  local front_tab
  main_terminal
  unshown_front
  record before list --json
  record_belfry server-before info "$term" --json
  quit_app
  mark
  open_real
  unshown_until 30 server-after "d.get('controller')" record_belfry info "$term" --json
  record after list --json
  record remote remote list --json
  unshown_alerts
  inside notify "$dir" notify --title "Remote loop" --body "nobody looked" --json
  WANT=$tab unshown_until 20 bells "len([e for e in d['entries'] if e.get('tabID') == want and e.get('source') in ('osc', 'cli')]) == 2" record bell list --json
  record_belfry server-unshown info "$term" --json
  print -r -- "{\"alive\": $(kill -0 "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$dir/info.json")" 2>/dev/null && print true || print false)}" > "$D/shell.json"
  record early pane output --tab "$tab" --json
  unshown_show
  wait_drawn
  wait_mine 30 mine
  say "$dir" 1
  wait_screen screen "$tab" "$dir"
  probe "$dir"
  record bells-after bell list --json
  record cleared bell clear --tab "$tab" --json
  events "$term" > "$D/events.txt"
}

# Another device takes the terminal while Batty is closed, on a server where both may
# take control from each other. So nothing but Batty's own rule keeps it from doing it.
unshown_elsewhere() {
  local front_tab holder second="$STATE/second-client"
  second_device elsewhere
  main_terminal
  unshown_front
  record_belfry server-before info "$term" --json
  quit_app
  unshown_until 20 free "not d.get('controller')" record_belfry info "$term" --json || err "Batty Beta is closed and still has control"
  # `$$` is the runner, also in the process of its own that a scenario has.
  /usr/bin/python3 -I "$HELPER" guard "$$" "${BELFRY:h}/remote-loop-holder" "$second" "$term" > "$D/holder.txt" 2> "$D/holder.err" < /dev/null &!
  holder=$!
  trap "kill -TERM $holder 2>/dev/null" EXIT
  unshown_until 20 taken "d.get('controller')" record_belfry info "$term" --json || err "the second device didn't take control: $(/usr/bin/tail -1 "$D/holder.txt")"
  mark
  open_real
  unshown_until 30 server-after "d.get('observerCount')" record_belfry info "$term" --json
  record remote remote list --json
  record after list --json
  unshown_alerts
  # Looking at it takes nothing either.
  unshown_show
  wait_drawn
  record shown-remote remote list --json
  record_belfry server-end info "$term" --json
  events "$term" > "$D/events.txt"
  kill -TERM "$holder"; trap - EXIT
  record cleared bell clear --tab "$tab" --json
  record close-tab tab close --tab "$tab" --json
  real_server loop
}

# Its program ends with a code while Batty Beta is closed, so no Tab of any version hears of
# it. Then the Tab is looked at for the first time, and every call after that must be answered
# at once (#1023). In the VM with `batty tab focus`. That would bring Batty Beta to the front,
# so on this Mac the Session before it is closed, which shows the Tab as well.
unshown_ended() {
  local front_tab n home vm=""
  [[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" != 1 ]] || vm=1
  main_terminal
  unshown_front
  home=$(field ids session)
  quit_app
  tell exit "$dir" exit 7
  mark
  open_real
  WANT=$term wait_json 45 "Batty Beta lists the ended terminal" remote "t(want).get('state') == 'exited'" remote list --json
  record after list --json
  # How long an answer takes here while nothing happens.
  for n in 1 2 3; do timed "idle-$n" list --json; done
  if [[ -n "$vm" ]]; then timed show tab focus "$tab"; else timed show tab close --tab "$front_tab" --json; fi
  timed answer-1 list --json
  WANT=$home test_json answer-1 "want in [w.get('selectedSessionID') for w in d['windows']]" || err "the ended Tab didn't come to be shown"
  wait_event 30 "the Tab says that its terminal ended" "$term" 'ended while away'
  for n in 2 3 4 5; do timed "answer-$n" list --json; sleep 0.5; done
  timed closed tab close --tab "$tab" --json
  timed answer-6 list --json
  events "$term" > "$D/events.txt"
  [[ -z "$vm" ]] || record close-front tab close --tab "$front_tab" --json
  # The next scenario needs a terminal of its own.
  keep term ""
}

unshown_many() {
  local front_tab n extra=() one
  local main_term main_tab main_dir
  main_terminal
  main_term=$term main_tab=$tab main_dir=$dir
  for n in {1..11}; do
    new_terminal "many-$n-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    extra+=("$term")
  done
  term=$main_term tab=$main_tab dir=$main_dir
  unshown_front
  quit_app
  mark
  open_real
  unshown_until 60 remote "len([x for x in d['terminals'] if x.get('controlledHere') and x.get('openTabID')]) == 12" record remote list --json
  record after list --json
  # Every Tab's lines, in the order of the log.
  /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aF ":RemoteTerminalBridge] " > "$D/events.txt"
  for one in "${extra[@]}"; do record terminate remote terminate "$one" --json; done
  WANT="${extra[*]}" unshown_until 20 left "not any(t(i).get('state') == 'running' for i in want.split())" record remote list --json || err "timeout: the extra terminals end"
  unshown_show
  wait_mine 30 mine
}

# --- What a program changes in its own Session, at once (#1339) -------------------

# edit <name> <batty args...>: one such request. A Batty that asks the user first says
# `waiting` after 100 s (exit 12): the rest would only wait as long, so this fails then.
edit() {
  inside "$1" "$dir" "${@:2}" --json
  ! test_json "$1" "d.get('exit') == 12"
}

# In a Session of the loop's own, so nothing of the user's is renamed, muted or recolored.
changes_made() {
  edit renamed session rename "Loop Session" || return 0
  edit look session set --color teal --symbol music --theme Nord || return 0
  # `list` has no color, symbol or Theme. Asked for once more, `changed` false says that they are set.
  edit look-again session set --color teal --symbol music --theme Nord || return 0
  edit titled tab rename "Loop Tab" || return 0
  edit background background apply --terminal-opacity 80 || return 0
  edit muted session mute || return 0
  edit reminded session remind "Loop Reminder" --in 60m || return 0
  # Belfry lists a terminal's last eight requests.
  record_belfry server-half info "$term" --json
  record during list --json
  edit reminders reminder list || return 0
  edit cancelled reminder cancel "$(/usr/bin/python3 -I -c 'import json, sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])["reminder"]["id"])
except Exception: print("none")' "$D/reminded.json")" || return 0
  edit unmuted session unmute || return 0
  edit background-reset background apply --none || return 0
  edit title-reset tab rename --reset || return 0
  edit look-reset session set --reset-color --reset-symbol --no-theme || return 0
  edit look-reset-again session set --reset-color --reset-symbol --no-theme || return 0
  edit name-reset session rename --reset || return 0
}

changes() {
  local front_tab session one
  session_in_front
  new_terminal "changing-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  session=$(field open sessionID)
  record before list --json
  for one in $(/usr/bin/python3 -I "$HELPER" session-tabs "$D/before.json" "$session"); do
    /usr/bin/grep -qxF "$one" "$OPENED" || err "refusing: the terminal's Session has a Tab that the loop didn't open"
  done
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"session\": \"$session\"}" > "$D/ids.json"
  record bells-before bell list --json
  changes_made
  record_belfry server info "$term" --json
  record after list --json
  record bells bell list --json
  record close tab close --tab "$tab" --json
  drop_terminal
  record close-front tab close --tab "$front_tab" --json
}

# The asking Session saved as a Project, at once (#1339). Batty Beta never opens it, so nothing
# starts. Its folder on the server is the run's own, so the runner takes it away at the end, as
# every Project of the loop (`remote-loop-helper.py projects`).
project_saved_at_once() {
  local folder=$dir/work
  # The Session still has a Tab of this Mac. It is left out, and the Session stays as it is (#1345).
  # Without a folder named, the Project gets the terminal's.
  edit mixed project create --from-session --name "$mixed" || return 0
  record projects-mixed project list --json
  record mixed-list list --json
  record close-front tab close --tab "$front_tab" --json
  edit created project create --from-session --name "$project" --path "$folder" --color amber --symbol-name envelope.fill || return 0
  record projects-created project list --json
  # Both were saved from this server, so its programs may see them.
  edit known project list || return 0
  edit taken project create --from-session --name "${(U)project}" || return 0
  # In the run's folder too, or the runner wouldn't take the Project away.
  edit edited project edit "$project" --color teal --path "$folder/moved" || return 0
  # Asked for once more, `changed` false says that it is set.
  edit edited-again project edit "$project" --color teal || return 0
  # Another symbol, and the open Session's as the app has it (#1358).
  edit symbol project edit "$project" --symbol-name point.3.filled.connected.trianglepath.dotted || return 0
  edit symbol-shown session info || return 0
  edit stranger project edit "$project of somebody else" --color red || return 0
}
project_save() {
  local one mixed
  session_in_front
  new_terminal "saving-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  session=$(field open sessionID)
  project="Remote Loop save $EPOCHSECONDS" mixed="Remote Loop mixed $EPOCHSECONDS"
  record before list --json
  for one in $(/usr/bin/python3 -I "$HELPER" session-tabs "$D/before.json" "$session"); do
    /usr/bin/grep -qxF "$one" "$OPENED" || err "refusing: the terminal's Session has a Tab that the loop didn't open"
  done
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"frontTab\": \"$front_tab\", \"session\": \"$session\", \"project\": \"$project\", \"mixed\": \"$mixed\", \"folder\": \"$dir/work\"}" > "$D/ids.json"
  record projects-before project list --json
  record bells-before bell list --json
  project_saved_at_once
  record projects-after project list --json
  record_belfry server info "$term" --json
  record after list --json
  record bells bell list --json
  record close tab close --tab "$tab" --json
  drop_terminal
}

# --- A Project that its server keeps running (#1023) -----------------------------
#
# Each scenario saves a Project of its own. A startup command needs the user's approval,
# and nothing here may give it, so the Projects that Batty starts have none: a second
# start would show as more terminals on the server. Where commands count, the other
# device starts the Project, and its Tabs run remote-loop-helper.py, which notes how
# often it was started and what was typed into it.

PROJECT_TABS='{"root": {"split": "horizontal", "children": [{"kind": "terminal", "tabs": [{"title": "Server"}, {"title": "Tests"}]}, {"kind": "terminal", "tabs": [{"title": "Shell"}]}]}}'

# Pairs a second device with a new server that lets both control each other's terminals.
# Its client folder is $STATE/second-client. The Tab that the other scenarios share goes
# with the server that ends now.
second_device() {  # second_device <kind>
  local second="$STATE/second-client"
  [[ -z "$(state tab)" ]] || record left-tab tab close --tab "$(state tab)" --json
  real_server "$1" --devices 2 --permissions controlOwn,observeOthers,controlOthers,logs
  # The codes work in their order; the first was Batty Beta's.
  /bin/mkdir -m 700 "$second"
  /usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["pairingCodes"][1])' "$STATE/ready.json" \
    | BELFRY_CLIENT_HOME="$second" tmo 40 "$BELFRY" hosts pair "127.0.0.1:$RELAY_PORT" --pin - --key-pin "$(state pin)" --json > "$D/second.json" 2> "$D/second.err" \
    || err "pairing the second device failed: $(/usr/bin/tail -1 "$D/second.err")"
}

# project_new <word> <layout>: saves it in Batty Beta. Sets project, project_id and
# project_dir. Its folder is what makes it the run's own
# (`remote-loop-helper.py projects`).
project_new() {
  project="Remote Loop $1 $EPOCHSECONDS"
  project_dir="$STATE/terminals/project-$1-$EPOCHSECONDS"
  /bin/mkdir -p "$project_dir"
  record "saved-$1" project create --name "$project" --path "$project_dir" --layout-json "$2" --json
  project_id=${(L)$(field "saved-$1" id)}
  [[ -n "$project_id" ]] || err "project create saved nothing: $(/usr/bin/head -c 200 "$D/saved-$1.err")"
  print -r -- "{\"project\": \"$project_id\", \"name\": \"$project\", \"folder\": \"$project_dir\"}" > "$D/project-$1.json"
}
# project_open <name>: opens it on the run's server, as an agent would, and brings Batty Beta to the front.
# Sets session, empty when nothing opened. The server's limit refuses before anything
# is made, so only that is asked again.
project_open() {
  local deadline=$(( SECONDS + 90 )) one
  while record "$1" project open "$project" --server "test-loop-$(state kind)" --json; /usr/bin/grep -qE "Too many new terminals|can't start more terminals right now" "$D/$1.err"; do
    (( SECONDS < deadline )) || err "timeout: the server's limits allow a new Project"
    sleep 2
  done
  project_opened "$1"
}
project_opened() {  # project_opened <name>: notes the Tabs of the Session that <name>.json names
  local one
  session=$(field "$1" sessionID)
  [[ -n "$session" ]] || return 0
  record "$1-list" list --json
  for one in $(/usr/bin/python3 -I "$HELPER" session-tabs "$D/$1-list.json" "$session"); do
    /usr/bin/grep -qxF "$one" "$OPENED" 2>/dev/null || opened "$one"
  done
}
# project_live <name> <count> [<watched>]: its Tabs are there, and Batty Beta controls
# all but the watched ones.
OF_PROJECT="[x for x in d['terminals'] if want in ((x.get('labels') or {}).get('belfry.project'), (x.get('labels') or {}).get('batty.project')) and x.get('openTabID')]"
project_live() {
  WANT=$project_id wait_json 45 "Batty Beta shows $2 terminals of the Project" "$1" \
    "(len($OF_PROJECT), len([x for x in $OF_PROJECT if x.get('controlledHere')])) == ($2, $(( $2 - ${3:-0} )))" remote list --json
}
# project_server <name>: what the server itself has, as <name>-run and <name>-all. No run is an answer.
project_server() { record_belfry "$1-run" project status "$project_id" --json; record_belfry "$1-all" list --json; }
wait_run() {  # wait_run <secs> <state in words> <name> <expression>
  local deadline=$(( SECONDS + $1 )) what=$2 name=$3 expr=$4
  while :; do
    record_belfry "$name" project status "$project_id" --json
    test_json "$name" "$expr" && return 0
    (( SECONDS < deadline )) || err "timeout: $what"
    sleep 0.5
  done
}
# project_close <name> [<others>]: closes its Session, which ends nothing, and waits until
# the server has heard of it. <others> devices keep control of something. After it, all that
# Batty Beta typed has reached the terminals.
project_close() {
  [[ -n "$session" ]] || err "no Session of the Project is known ($1)"
  record "$1" session close --session "$session" --json
  wait_run 20 "Batty Beta has let the Project go" "$1-run" "len(d['connected']) == ${2:-0}"
}
# project_end <name> [--force]: ends it as an agent would.
project_end() { local name=$1; shift; record "$name" remote terminate --project "$project" --server "test-loop-$(state kind)" "$@" --json; }
ends_sent() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" 2>/dev/null | /usr/bin/grep -aF ":AppStateStore+ProjectEnd] end project $project_id " | /usr/bin/grep -aF ": sending, members "; }
# Ends what runs of it, so that no later scenario meets it.
project_over() { record_belfry "over-${1:-project}" project end "$project_id" --yes --json; }
# project_term <list> <title>: the id and the Tab of the Project's terminal with this name. The server
# still lists those of earlier Projects, which ended, with the same names.
project_term() {
  /usr/bin/python3 -I -c 'import json, sys
print(*next(((t["id"], t.get("openTabID") or "") for t in json.load(open(sys.argv[1]))["terminals"] if t.get("description") == sys.argv[2]
             and sys.argv[3] in ((t.get("labels") or {}).get("belfry.project"), (t.get("labels") or {}).get("batty.project"))), ()))' "$D/$1.json" "$2" "$project_id"
}

# `project list` and `project open` by the terminal's program: one Project that was opened on the run's
# server before, and one that never was, in a folder of this Mac that is named nowhere else.
front_app() { /usr/bin/lsappinfo info -only bundleid "$(/usr/bin/lsappinfo front)" 2>/dev/null; }
project_inside() {
  local other deadline
  new_terminal "projects-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  other="Remote Loop private $EPOCHSECONDS"
  record saved-private project create --name "$other" --path "$HOME/Public" --layout-json "$PROJECT_TABS" --json
  project_new open "$PROJECT_TABS"
  project_open known
  project_close known-closed
  project_over known
  project_server known
  print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"project\": \"$project\", \"folder\": \"$project_dir\", \"private\": \"$other\", \"path\": \"$HOME/Public\", \"app\": \"$BUNDLE_ID\"}" > "$D/ids.json"
  # So that coming forward would show. On the user's Mac nothing is put in front.
  [[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" != 1 ]] || /usr/bin/open -a Finder
  record bells-before bell list --json
  record before list --json
  front_app > "$D/front-before.txt"
  inside listed "$dir" project list --json
  # The limits of the server and of Batty refuse before anything is made, so only that is asked again.
  deadline=$(( SECONDS + 90 ))
  while inside first "$dir" project open "$project" --json; test_json first '"many terminals now" in d["stdout"] or "too many new" in d["stdout"]'; do
    (( SECONDS < deadline )) || err "timeout: the limits allow a new Project"
    sleep 10
  done
  record during list --json
  # Its Session may not be the one in front. Its Tabs are noted, so that the run closes them.
  /usr/bin/python3 -I -c 'import json, sys
before, during = ([s["id"] for w in json.load(open(one))["windows"] for s in w["sessions"]] for one in sys.argv[1:3])
json.dump({"sessionID": next((s for s in during if s not in before), "")}, open(sys.argv[3], "w"))' "$D/before.json" "$D/during.json" "$D/shown.json"
  project_opened shown
  project_server server
  inside second "$dir" project open "${(L)$(field project-open project)}" --json
  inside private "$dir" project open "$other" --json
  inside invented "$dir" project open "Remote Loop nobody $EPOCHSECONDS" --json
  front_app > "$D/front-after.txt"
  record after list --json
  project_server server-again
  record_belfry server-requests info "$term" --json
  record bells bell list --json
  [[ -z "$session" ]] || record closed session close --session "$session" --json
  project_over
  record close tab close --tab "$tab" --json
  drop_terminal
}

# The other device starts the Project, as another Mac's Batty would.
# project_elsewhere <programs|commands|shells>: the saved Project's file for it, and its answer.
project_file() {
  /usr/bin/python3 -I -c 'import json, shlex, sys
kind, project, name, folder, helper, out = sys.argv[1:]
tabs = []
for n, title in enumerate(("Server", "Tests", "Shell"), 1):
    tab = {"title": title}
    if kind == "programs": tab |= {"program": shlex.join(["/usr/bin/python3", "-I", helper, "terminal", f"{folder}/{n}"]), "command": f"echo loop-{n}"}
    if kind == "commands": tab["command"] = f"echo ran >> {shlex.quote(folder)}/ran-{n}"
    tabs.append(tab)
json.dump({"id": project, "name": name, "folder": folder, "tabs": tabs}, open(out, "w"))' "$1" "$project_id" "$project" "$project_dir" "$HELPER" "$STATE/project.json"
}
other_device_starts() { save other "${BELFRY:h}/remote-loop-holder" start "$STATE/second-client" "$STATE/project.json"; return 0; }
# As ⌘T on the other Mac: one more terminal in the run, "Elsewhere", with a program in $project_dir/4.
other_device_adds() {
  /usr/bin/python3 -I -c 'import json, shlex, sys
project, folder, helper, out = sys.argv[1:]
program = shlex.join(["/usr/bin/python3", "-I", helper, "terminal", f"{folder}/4"])
json.dump({"id": project, "name": "", "folder": folder, "tabs": [{"title": "Elsewhere", "program": program}]}, open(out, "w"))' "$project_id" "$project_dir" "$HELPER" "$STATE/added.json"
  save added "${BELFRY:h}/remote-loop-holder" add "$STATE/second-client" "$STATE/added.json"
  wait_for 30 "the program in the added terminal runs" test -s "$project_dir/4/info.json"
}
# The Tabs of the Project in Batty have the same commands, which nobody approved. So a
# question here, or a line in a terminal, is one too many.
project_with_commands() {  # project_with_commands <word> <command 1> <command 2> <command 3>
  project_new "$1" "$(/usr/bin/python3 -I -c 'import json, sys
print(json.dumps({"root": {"kind": "terminal", "tabs": [{"title": t, "command": c} for t, c in zip(("Server", "Tests", "Shell"), sys.argv[1:])]}}))' "${@[2,-1]}")"
}
project_of_programs() {  # project_of_programs <word>
  local n
  project_with_commands "$1" "echo loop-1" "echo loop-2" "echo loop-3"
  project_file programs
  other_device_starts
  for n in 1 2 3; do wait_for 30 "program $n of the Project runs" test -s "$project_dir/$n/info.json"; done
}
# How often each program ran, and what was typed into those that still run.
project_counted() {  # project_counted <numbers...>
  local n
  for n in 1 2 3; do /bin/cp "$project_dir/$n/starts" "$D/starts-$n.txt"; done
  for n in "$@"; do tell "stray-$n" "$project_dir/$n" stray; done
}

# What the user arranges in a running Project (#1134). Only views can be added or closed here:
# a terminal from `batty` gets no place in the run, and nothing moves a divider or swaps Panes.

# project_pane <list> <kind or Tab name>: the Pane in $session that shows this view, or has this Tab.
project_pane() {
  /usr/bin/python3 -I -c 'import json, sys
def panes(n):
    if isinstance(n, dict): return [n] if "tabs" in n else [p for v in n.values() for p in panes(v)]
    return [p for v in n for p in panes(v)] if isinstance(n, list) else []
tree, session, what = json.load(open(sys.argv[1])), *sys.argv[2:]
print(next((p["id"] for w in tree["windows"] for s in w["sessions"] if s["id"] == session for p in panes(s["root"])
            if p.get("kind") == what or what in [t["title"] for t in p["tabs"]]), ""))' "$D/$1.json" "$session" "$2"
}
# project_saved <name> <expression>: what the server has once the change is there, as <name>-run. One
# that doesn't come is an answer, for the checker.
project_saved() { unshown_until 20 "$1-run" "$2" record_belfry project status "$project_id" --json || :; }
# project_view <kind> <Tab name>: a view of the run's server below the Pane with that Tab.
project_view() {
  local pane folder=()
  record "panes-$1" list --json
  pane=$(project_pane "panes-$1" "$2")
  [[ -n "$pane" ]] || err "no Pane of the Project has the Tab $2"
  [[ "$1" != git-status ]] || folder=(--path "$project_dir")
  record "view-$1" pane split --pane "$pane" --vertical --view "$1" --server "test-loop-$(state kind)" "${folder[@]}" --json
  project_saved "with-$1" "'$1' in (d.get('arrangement') or '')"
}
# A Session with a view stays when its Tabs are closed, which is all that `recover` does. So a
# scenario that stops closes it, as the EXIT trap, where $session is gone already.
close_views() { [[ -z "${1:-}" ]] || tmo 20 "$CLI" session close --session "$1" --json < /dev/null > /dev/null 2>&1; }

project_arranged() {
  local pane
  project_new arranged "$PROJECT_TABS"
  project_open first
  trap "close_views $session" EXIT
  project_live remote 3
  project_server server
  # A new name goes along with the next change.
  one=( $(project_term remote Shell) )
  record renamed tab rename "Renamed" --tab "${one[2]}" --json
  WANT=${one[1]} wait_json 20 "the server has the Tab's new name" named "t(want).get('description') == 'Renamed'" remote list --json
  project_view git-status Server
  project_view system-metrics Renamed
  record before list --json
  project_close closed
  project_open again
  trap "close_views $session" EXIT
  project_live remote-again 3
  project_server server-again
  # A Tab closed as with ⌘W keeps its place, and a closed view goes. Had the attach written
  # something by itself, this would be one write more.
  one=( $(project_term remote-again Tests) )
  record tab-closed tab close --tab "${one[2]}" --json
  project_live remote-closed 2
  pane=$(project_pane again-list git-status)
  if [[ -n "$pane" ]]; then
    record view-closed pane close --pane "$pane" --json
    project_saved without-git-status "'git-status' not in (d.get('arrangement') or 'git-status')"
  fi
  project_close closed-again
  project_open third
  trap "close_views $session" EXIT
  project_live remote-third 3
  project_server server-third
  project_close closed-third
  trap - EXIT
  project_over
}

# The other device's Tab has no place in the arrangement until this Mac, which shows it since the
# attach, writes its next change.
project_arranged_both() {
  second_device arrangedboth
  project_new arrangedboth "$PROJECT_TABS"
  project_open first
  trap "close_views $session" EXIT
  project_live remote 3
  project_server server
  project_view git-status Server
  other_device_adds
  wait_run 20 "the added Tab has its place in the run" added-run "len(d['slots']) == 4"
  project_close closed
  project_open again
  trap "close_views $session" EXIT
  project_live remote-again 4
  project_view system-metrics Shell
  record before list --json
  project_close closed-again
  project_open third
  trap "close_views $session" EXIT
  project_live remote-third 4
  project_server server-third
  project_close closed-third
  trap - EXIT
  /bin/cp "$project_dir/4/starts" "$D/starts-4.txt"
  tell stray-4 "$project_dir/4" stray
  project_over
  real_server loop
}

# The other device adds a Tab while the Session is open. Batty Beta gets no hint: `list` reads only
# what it shows, so the Tab comes by itself. Nobody gives it a place in the arrangement: the holder
# writes none, and Batty Beta doesn't take what it adds itself for the user's change.
project_added() {
  second_device added
  project_new added "$PROJECT_TABS"
  project_open first
  trap "close_views $session" EXIT
  project_live remote 3
  project_server server
  # The new Tab lands in the other Pane, so the focus would have to move to get there.
  one=( $(project_term remote Shell) )
  record focus tab focus "${one[2]}"
  sleep 1
  record before list --json
  other_device_adds
  wait_run 20 "the added Tab has its place in the run" added-run "len(d['slots']) == 4"
  # Seconds with a server that pushes its list, and a minute with an older one.
  unshown_until 90 arrived "any(x['title'] == 'Elsewhere' for x in tabs())" record list --json || :
  # A second one, or a write, would come in these seconds.
  sleep 5
  record after list --json
  record remote-added remote list --json
  project_server server-added
  project_close closed
  project_open again
  trap "close_views $session" EXIT
  project_live remote-again 4
  project_server server-again
  project_close closed-again
  trap - EXIT
  /bin/cp "$project_dir/4/starts" "$D/starts-4.txt"
  tell stray-4 "$project_dir/4" stray
  project_over
  real_server loop
}

# The relay is what is away, not the server: so the server can be asked what it has meanwhile.
project_arranged_away() {
  local found
  project_new arrangedaway "$PROJECT_TABS"
  project_open first
  trap "close_views $session" EXIT
  project_live remote 3
  project_server server
  relay_down
  unshown_until 30 away "d.get('errors')" record remote list --json || :
  # Looks for the change on the server for 20 s, in which Batty Beta tries to write it, and can't.
  project_view system-metrics Shell
  record before list --json
  quit_app
  open_real
  unshown_until 30 away-again "d.get('errors')" record remote list --json || :
  # Whatever starts by itself does so in these seconds.
  sleep 10
  record relaunched-list list --json
  project_server server-away
  # The Session that has the Tab now. None is an answer, for the checker.
  one=( $(project_term remote Shell) )
  found=$(/usr/bin/python3 -I "$HELPER" session-of "$D/relaunched-list.json" "${one[2]}")
  print -r -- "{\"sessionID\": \"$found\"}" > "$D/relaunched.json"
  session=${found:-$session}
  trap "close_views $session" EXIT
  relay_up
  # A Tab that has stopped trying waits for the next poll of the list.
  WANT=$project_id wait_json 150 "Batty Beta controls the three terminals again" remote-after \
    "(len($OF_PROJECT), len([x for x in $OF_PROJECT if x.get('controlledHere')])) == (3, 3)" remote list --json
  unshown_until 90 arrived-run "'system-metrics' in (d.get('arrangement') or '')" record_belfry project status "$project_id" --json || :
  record after list --json
  project_server server-after
  project_close closed
  project_open again
  trap "close_views $session" EXIT
  project_live remote-again 3
  project_server server-again
  project_close closed-again
  trap - EXIT
  project_over
}

# What a relaunch does (#1132). Everything of it is counted on the server.

# hold <client folder> <name> <terminal> [take]: that device controls the terminal until
# `kill -TERM $holding`; its word is <name>.txt. With Batty Beta's own folder the server
# can't tell it from Batty Beta: it is the old stream of a Batty that is gone, or the other
# app of this Mac. `take` takes control from whoever has it.
hold() {
  /usr/bin/python3 -I "$HELPER" guard "$$" "${BELFRY:h}/remote-loop-holder" ${4:+$4} "$1" "$3" > "$D/$2.txt" 2> "$D/$2.err" < /dev/null &!
  holding=$!
  wait_for 20 "the second client controls the terminal ($2)" /usr/bin/grep -qx controls "$D/$2.txt"
}
# What the holder said until now. Once its Project ends, it also says that its stream ended.
keep_holder() { /bin/cp "$D/holder.txt" "$D/holder-kept.txt"; }
# Batty Beta is closed, and the server has heard of it: <others> devices are still there.
project_quit() {  # project_quit <name> [<others>]
  quit_app
  wait_run 20 "Batty Beta has let the Project go" "$1-run" "len(d['connected']) == ${2:-0}"
}
# project_session <list> <remote list> <title>: sets session to the one that has the Tab
# of this terminal now.
project_session() {
  local one=( $(project_term "$2" "$3") )
  session=$(/usr/bin/python3 -I "$HELPER" session-of "$D/$1.json" "${one[2]}")
  [[ -n "$session" ]] || err "no Session has the Project's Tab after the relaunch"
}
# project_shown <list> <remote list>: a terminal whose Tab is in front in its Pane, in $session.
project_shown() {
  /usr/bin/python3 -I -c 'import json, sys
def panes(n):
    if isinstance(n, dict): return [n] if "tabs" in n else [p for v in n.values() for p in panes(v)]
    return [p for v in n for p in panes(v)] if isinstance(n, list) else []
tree, listed = (json.load(open(f)) for f in sys.argv[1:3])
front = {p.get("activeTabID") for w in tree["windows"] for s in w["sessions"] if s["id"] == sys.argv[3] for p in panes(s["root"])}
print(next((t["id"] for t in listed["terminals"] if t.get("openTabID") in front and t.get("controlledHere")), ""))' "$D/$1.json" "$D/$2.json" "$session"
}
# The app's own word that a check found the Project over. The CLI has no text of a Tab.
project_said_over() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aF "project $project_id of session" | /usr/bin/grep -aqF "isn't running any more; started again false"; }
OWN_KEY="(d.get('controlledBy') or {}).get('keyHash')"

project_relaunch_elsewhere() {
  local other own taker began shown
  second_device relaunchelsewhere
  project_of_programs relaunchelsewhere
  one=$(/usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["terminal"])' "$project_dir/3/info.json")
  hold "$STATE/second-client" holder "$one"; other=$holding
  trap "kill -TERM $other 2>/dev/null" EXIT
  project_open first
  project_live remote 3 1
  project_server server
  project_quit free 1
  other_device_adds
  mark
  open_real
  # The two that Batty Beta had, the one the other device has, and the new one, which it only watches.
  project_live remote-after 4 2
  record after list --json
  project_server server-after
  project_session after remote-after Server
  # Once more, and now the server still counts Batty Beta's old stream, as after a crash. The
  # Tab in front waits for its end. Meanwhile the other device takes control and lets go.
  shown=$(project_shown after remote-after)
  [[ -n "$shown" ]] || err "no Tab in front controls its terminal"
  project_quit free-again 1
  hold "$STATE/client" old "$shown"; own=$holding
  trap "kill -TERM $other $own 2>/dev/null" EXIT
  mark
  began=$EPOCHREALTIME
  open_real
  unshown_until 30 waiting "d.get('observerCount') and $OWN_KEY" record_belfry info "$shown" --json || err "Batty Beta doesn't watch its terminal: $(/usr/bin/tail -1 "$D/old.txt")"
  hold "$STATE/second-client" taker "$shown" take; taker=$holding
  trap "kill -TERM $other $own $taker 2>/dev/null" EXIT
  record_belfry taken info "$shown" --json
  kill -TERM "$taker"
  printf '{"seconds": %.1f, "terminal": "%s"}\n' $(( EPOCHREALTIME - began )) "$shown" > "$D/let-go.json"
  # Control that Batty Beta takes now is the result, so these waits end quietly.
  unshown_until 10 freed "not d.get('controlledBy')" record_belfry info "$shown" --json || :
  # Its place as a watcher must not be taken for Batty Beta's.
  kill -TERM "$own"
  sleep 10
  record_belfry left info "$shown" --json
  record remote-left remote list --json
  events "$shown" > "$D/events.txt"
  record again-list list --json
  project_session again-list remote-left Server
  project_close closed 1
  project_server server-again
  project_counted 1 2 3
  /bin/cp "$project_dir/4/starts" "$D/starts-4.txt"
  tell stray-4 "$project_dir/4" stray
  keep_holder
  kill -TERM "$other"; trap - EXIT
  project_over
  real_server loop
}

project_relaunch_closed() {
  second_device relaunchclosed
  project_of_programs relaunchclosed
  project_open first
  project_live remote 3
  project_server server
  one=( $(project_term remote Tests) )
  record tab-closed tab close --tab "${one[2]}" --json
  project_live remote-closed 2
  project_quit free
  # And one ends while nobody looks.
  tell exit "$project_dir/3" exit 7
  wait_run 20 "the program has ended" exited-run "[s['state'] for s in d['slots']].count('exited') == 1"
  mark
  open_real
  WANT=$project_id wait_json 45 "Batty Beta controls what it had" remote-live "len([x for x in $OF_PROJECT if x.get('controlledHere')]) == 1" remote list --json
  # A Tab that comes back does so once the server has answered, a moment later.
  sleep 10
  record remote-after remote list --json
  record after list --json
  project_server server-after
  project_session after remote-after Server
  # The ended one gives up its place when it is closed, as before the relaunch.
  one=( $(project_term remote-after Shell) )
  if [[ -n "${one[2]:-}" ]]; then
    record focus tab focus "${one[2]}"
    wait_event 30 "the Tab says that its terminal ended" "${one[1]}" 'ended while away|exited code='
    record ended-closed tab close --tab "${one[2]}" --json
    wait_run 20 "the closed Tab has lost its place" removed-run "len(d['slots']) == 2"
  fi
  project_close closed
  project_open again
  project_live remote-again 2
  project_server server-again
  project_close closed-again
  project_counted 1 2
  project_over
  real_server loop
}

project_relaunch_ended() {
  local old
  project_new relaunchended "$PROJECT_TABS"
  project_open first
  project_live remote 3
  project_server server
  project_quit free
  project_over while-closed
  wait_run 20 "nothing of the Project runs" ended-run "d['state'] == 'ended'"
  mark
  open_real
  wait_for 45 "Batty Beta says that the Project isn't running any more" project_said_over
  record remote-after remote list --json
  record after list --json
  project_server server-after
  project_session after remote-after Server
  old=$session
  print -r -- "$old" > "$D/old.txt"
  # As the Tabs advise. The new Session takes the old one's place.
  project_open again
  WANT=$project_id wait_json 45 "Batty Beta shows what was started" remote-again \
    "len([x for x in $OF_PROJECT if x.get('state') == 'running' and x.get('controlledHere')]) == 3" remote list --json
  project_server server-again
  project_close closed
  project_over
}

project_relaunch_away() {
  local own shown froze pid=$(state pid)
  project_new relaunchaway "$PROJECT_TABS"
  project_open first
  project_live remote 3
  project_server server
  # 1. The server stands still over two launches.
  project_quit free
  trap "kill -CONT $pid" EXIT
  kill -STOP "$pid" || err "SIGSTOP"
  mark
  # `remote list` would wait for the server too, for longer than a call may take here.
  for one in away away-again; do
    open_real
    sleep 12
    record "$one-list" list --json
    print -r -- "{\"server\": \"$(/bin/ps -o state= -p "$pid" | /usr/bin/cut -c1)\"}" > "$D/$one.json"
    [[ "$one" == away-again ]] || quit_app
  done
  kill -CONT "$pid"
  # A Tab that has stopped trying waits for the next poll of the list.
  WANT=$project_id wait_json 150 "Batty Beta controls the three terminals again" remote-after \
    "(len($OF_PROJECT), len([x for x in $OF_PROJECT if x.get('controlledHere')])) == (3, 3)" remote list --json
  record after list --json
  project_server server-after
  # A server that is away says nothing about the Project.
  print -r -- "{\"over\": $(project_said_over && print true || print false)}" > "$D/said.json"
  project_session after remote-after Shell
  # 2. It still counts Batty Beta's old stream at the launch, and stands still right after it
  # for longer than a Tab waits for the end of one. The Tab gets its control back.
  shown=$(project_shown after remote-after)
  [[ -n "$shown" ]] || err "no Tab in front controls its terminal"
  project_quit free-again
  hold "$STATE/client" old "$shown"; own=$holding
  trap "kill -CONT $pid; kill -TERM $own 2>/dev/null" EXIT
  mark
  open_real
  unshown_until 30 waiting "d.get('observerCount') and $OWN_KEY" record_belfry info "$shown" --json || err "Batty Beta doesn't watch its terminal: $(/usr/bin/tail -1 "$D/old.txt")"
  kill -STOP "$pid" || err "SIGSTOP"
  froze=$EPOCHREALTIME
  sleep 5
  kill -TERM "$own"
  sleep 50
  kill -CONT "$pid"
  printf '{"seconds": %.1f, "terminal": "%s"}\n' $(( EPOCHREALTIME - froze )) "$shown" > "$D/froze.json"
  WANT=$shown unshown_until 90 remote-back "t(want).get('controlledHere')" record remote list --json || :
  record_belfry back info "$shown" --json
  events "$shown" > "$D/events.txt"
  trap - EXIT
  record back-list list --json
  project_session back-list remote-back Shell
  project_close closed
  project_server server-again
  project_over
}

# The run's server restarts under two Projects that Batty Beta shows. The other device started
# the first, with commands that the server typed and that count. Batty Beta started the second,
# without any, and brings it back when it is opened again.
said_lost() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aF "project $1 of session" | /usr/bin/grep -aqF "isn't running any more; started again false, lost true"; }
project_server_restart() {
  local n kept=() back=() kept_session back_session
  # The server types into the login shell, whose history keeps it.
  [[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" == 1 ]] || err "refusing: only in the VM"
  restart_offered || return 0
  second_device serverrestart
  save_ready ready-0
  project_with_commands kept "echo ran >> '$STATE/typed-again'" "echo ran >> '$STATE/typed-again'" "echo ran >> '$STATE/typed-again'"
  project_file commands
  other_device_starts
  for n in 1 2 3; do wait_for 30 "the server has typed command $n" test -s "$project_dir/ran-$n"; done
  project_open kept
  project_live kept-remote 3
  project_server kept-server
  kept=("$project" "$project_id" "$project_dir"); kept_session=$session
  project_new back "$PROJECT_TABS"
  project_open back
  project_live back-remote 3
  project_server back-server
  back=("$project" "$project_id" "$project_dir"); back_session=$session
  record before list --json
  mark
  server_restart 1
  # Batty Beta finds out by itself: \`remote list\` would ask the server for it.
  wait_for 130 "Batty Beta says that the server lost the first Project" said_lost "${kept[2]}"
  wait_for 130 "Batty Beta says that the server lost the second Project" said_lost "${back[2]}"
  # Whatever starts by itself does so in these seconds.
  sleep 10
  record after list --json
  project_server back-server-after
  project_id=${kept[2]}; project_server kept-server-after
  project=${back[1]} project_id=${back[2]} project_dir=${back[3]}
  project_open back-again
  project_live back-remote-again 3
  project_server back-server-again
  # And it is only shown now.
  project_open back-third
  sleep 10
  project_server back-server-third
  project_id=${kept[2]}; project_server kept-server-third
  /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aF ":AppStateStore+RunRestore] project " > "$D/over.txt"
  for n in 1 2 3; do /bin/cp "${kept[3]}/ran-$n" "$D/starts-$n.txt"; done
  print -r -- "{\"typedAgain\": $([[ -e "$STATE/typed-again" ]] && print true || print false)}" > "$D/typed.json"
  record kept-closed session close --session "$kept_session" --json
  record back-closed session close --session "$back_session" --json
  server_left
  real_server loop
}

project_scenario() {
  local holding project project_id project_dir session one pid what holder n held free tab front_tab
  case "$1" in
  project-save) project_save ;;
  project-open) project_inside ;;
  project-start)
    project_new start "$PROJECT_TABS"
    record before list --json
    # Without `--server` it opens on this Mac, and the server hears nothing of it (#1349).
    record here project open "$project" --json
    project_opened here
    record here-remote remote list --json
    project_server here
    record here-closed session close --session "$session" --json
    project_open first
    # That it was opened on the server isn't saved in it.
    record listed project list --json
    project_live remote 3
    project_server server
    # A second Open leads to the same Session, and starts nothing.
    project_open again
    project_server server-again
    project_close closed
    project_server server-closed
    project_over ;;
  project-again)
    project_new again "$PROJECT_TABS"
    project_open first
    project_live remote 3
    project_server server
    one=( $(project_term remote Tests) )
    record renamed tab rename "Renamed" --tab "${one[2]}" --json
    WANT=${one[1]} wait_json 20 "the server has the Tab's new name" named "t(want).get('description') == 'Renamed'" remote list --json
    one=( $(project_term remote Shell) )
    record terminated remote terminate "${one[1]}" --json
    wait_run 20 "the ended Tab has lost its place" changed-run "len(d['slots']) == 2"
    project_close closed
    project_open again
    project_live remote-again 2
    project_server server-again
    project_close closed-again
    project_over ;;
  project-relaunch)
    project_new relaunch "$PROJECT_TABS"
    project_open first
    project_live remote 3
    project_server server
    quit_app
    mark
    open_real
    project_live remote-after 3
    record after list --json
    # The Session that has them now; its id may be another one.
    one=( $(project_term remote-after Server) )
    session=$(/usr/bin/python3 -I "$HELPER" session-of "$D/after.json" "${one[2]}")
    [[ -n "$session" ]] || err "no Session has the Project's Tab after the relaunch"
    project_close closed
    project_open again
    project_live remote-again 3
    project_server server-again
    project_close closed-again
    project_over ;;
  project-relaunch-elsewhere) project_relaunch_elsewhere ;;
  project-relaunch-closed) project_relaunch_closed ;;
  project-relaunch-ended) project_relaunch_ended ;;
  project-relaunch-away) project_relaunch_away ;;
  project-server-restart) project_server_restart ;;
  project-ended)
    project_new ended "$PROJECT_TABS"
    project_open first
    project_live remote 3
    project_server server
    for one in Server Tests Shell; do record "terminated-$one" remote terminate "${$(project_term remote $one)%% *}" --json; done
    wait_run 20 "nothing of the Project runs" ended-run "d['state'] == 'ended'"
    project_open again
    project_live remote-again 3
    project_server server-again
    project_close closed
    project_over ;;
  project-frozen)
    project_new frozen "$PROJECT_TABS"
    record before list --json
    pid=$(state pid)
    trap "kill -CONT $pid" EXIT
    kill -STOP "$pid" || err "SIGSTOP"
    project_open frozen
    kill -CONT "$pid"; trap - EXIT
    record after list --json
    wait_json 60 "Batty Beta reaches the server again" reached "not d.get('errors')" remote list --json
    project_server server-frozen
    project_open first
    project_live remote 3
    project_server server
    project_close closed
    project_over ;;
  project-dropped)
    pid=$(state relay-ready)
    [[ "$pid" == <-> ]] || err "the relay's pid isn't known"
    # What is lost is found by its size (`remote-loop-helper.py relay`), so these have long names.
    for what in answer request; do
      project_new "$what" "$(/usr/bin/python3 -I -c 'import json
print(json.dumps({"root": {"kind": "terminal", "tabs": [{"title": f"Tab {n} " + "x" * 110} for n in range(1, 13)]}}))')"
      # Once a device has used up its burst, the server lets it create once in 10 s. A
      # refusal would be the answer that gets lost, or the one to the start that Batty
      # repeats, after which it can only say that the Project may have started.
      sleep 11
      /bin/rm -f "$STATE/relay-ready.lost"
      print -r -- "$what" > "$STATE/relay-ready.lose"
      kill -USR2 "$pid" || err "SIGUSR2"
      project_open "$what"
      /bin/cp "$STATE/relay-ready.lost" "$D/$what-lost.txt" 2>/dev/null || : > "$D/$what-lost.txt"
      [[ -z "$session" ]] || project_live "$what-remote" 12
      project_server "$what-server"
      [[ -z "$session" ]] || project_close "$what-closed"
      project_over "$what"
    done ;;
  project-twice)
    second_device twice
    project_new twice "$PROJECT_TABS"
    project_file shells
    record before list --json
    local running=()
    ( record one project open "$project" --server "test-loop-$(state kind)" --json ) & running+=($!)
    ( record two project open "$project" --server "test-loop-$(state kind)" --json ) & running+=($!)
    ( other_device_starts ) & running+=($!)
    wait $running
    for one in one two other; do [[ -s "$D/$one.rc" ]] || err "timeout: three opens at once ($one)"; done
    project_opened two
    project_opened one
    project_live remote 3
    project_server server
    project_close closed
    project_over
    real_server loop ;;
  project-elsewhere)
    second_device elsewhere
    project_of_programs elsewhere
    # What the other device shows is only watched.
    one=$(/usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["terminal"])' "$project_dir/1/info.json")
    /usr/bin/python3 -I "$HELPER" guard "$$" "${BELFRY:h}/remote-loop-holder" "$STATE/second-client" "$one" > "$D/holder.txt" 2> "$D/holder.err" < /dev/null &!
    holder=$!
    trap "kill -TERM $holder 2>/dev/null" EXIT
    wait_run 20 "the other device controls its Tab" taken-run "len(d['connected']) == 1"
    project_open first
    project_live remote 3 1
    project_server server
    project_close closed 1
    project_open again
    project_live remote-again 3 1
    project_server server-again
    project_close closed-again 1
    project_counted 1 2 3
    keep_holder
    kill -TERM "$holder"; trap - EXIT
    project_over
    real_server loop ;;
  project-ended-tab)
    second_device endedtab
    project_of_programs endedtab
    project_open first
    project_live remote 3
    project_close closed
    # It ends while nobody looks.
    tell exit "$project_dir/2" exit 7
    wait_run 20 "the program has ended" exited-run "[s['state'] for s in d['slots']].count('exited') == 1"
    mark
    project_open again
    WANT=$project_id wait_json 45 "Batty Beta shows the ended Tab too" remote-again "len($OF_PROJECT) == 3" remote list --json
    project_server server-again
    # A Tab that runs, shown for the first time in the same way, for comparison.
    one=( $(project_term remote-again Shell) )
    record focus-running tab focus "${one[2]}"
    sleep 0.5
    record focus-running-list list --json
    one=( $(project_term remote-again Tests) )
    record focus tab focus "${one[2]}"
    wait_event 30 "the Tab says that its terminal ended" "${one[1]}" 'ended while away|exited code='
    record tab-closed tab close --tab "${one[2]}" --json
    wait_run 20 "the closed Tab has lost its place" removed-run "len(d['slots']) == 2"
    project_close closed-again
    project_open third
    project_live remote-third 2
    project_server server-third
    project_close closed-third
    project_counted 1 3
    project_over
    real_server loop ;;
  project-detach)
    # `session close` is Detach Project. The other device's programs keep what is typed.
    second_device detach
    project_of_programs detach
    project_open first
    project_live remote 3
    project_server server
    project_close detached
    project_server server-detached
    record remote-detached remote list --json
    project_open again
    project_live remote-again 3
    project_server server-again
    project_close closed
    project_counted 1 2 3
    project_over
    real_server loop ;;
  project-arranged) project_arranged ;;
  project-arranged-both) project_arranged_both ;;
  project-arranged-away) project_arranged_away ;;
  project-added) project_added ;;
  project-reconnect-held)
    project_new held "$PROJECT_TABS"
    project_open first
    project_live remote 3
    project_server server
    one=( $(project_term remote Tests) ); held=${one[1]}
    one=( $(project_term remote Server) ); free=${one[1]}
    project_close closed
    # As the other app of this Mac: a client with Batty Beta's own key.
    hold "$STATE/client" holder "$held"
    trap "kill -TERM $holding 2>/dev/null" EXIT
    mark
    # Not Reconnect Last, which only the menu has; it asks the same function.
    for one in held free; do
      record "attach-$one" remote attach "${(P)one}" --json
      tab=$(field "attach-$one" tabID)
      [[ -z "$tab" ]] || opened "$tab"
    done
    wait_server 30 "the other client's terminal has a watcher" held "$held" "d.get('observerCount')"
    WANT=$free wait_json 30 "Batty Beta controls the free terminal" remote-reconnected "t(want).get('controlledHere') is True" remote list --json
    events "$held" > "$D/events.txt"
    project_server server-after
    for one in held free; do
      tab=$(field "attach-$one" tabID)
      [[ -z "$tab" ]] || record "closed-$one" tab close --tab "$tab" --json
    done
    keep_holder
    kill -TERM "$holding"; trap - EXIT
    project_over ;;
  project-end)
    # The other device's Tab is in use, so nothing ends without --force. Shells only: the Open
    # after it starts them, and a command would need the user's yes.
    second_device end
    project_new end "$PROJECT_TABS"
    project_file shells
    other_device_starts
    one=$(/usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["terminals"][0])' "$D/other.json")
    [[ -n "$one" ]] || err "the other device started nothing"
    /usr/bin/python3 -I "$HELPER" guard "$$" "${BELFRY:h}/remote-loop-holder" "$STATE/second-client" "$one" > "$D/holder.txt" 2> "$D/holder.err" < /dev/null &!
    holder=$!
    trap "kill -TERM $holder 2>/dev/null" EXIT
    wait_run 20 "the other device controls its Tab" taken-run "len(d['connected']) == 1"
    project_open first
    project_live remote 3 1
    project_server server
    mark
    project_end refused
    project_server server-refused
    /bin/cp "$D/holder.txt" "$D/holder-refused.txt"
    project_end ended --force
    project_server server-ended
    # The app's log can be a moment late.
    for n in {1..20}; do [[ -n "$(ends_sent)" ]] && break; sleep 0.5; done
    ends_sent > "$D/sent.txt"
    record remote-ended remote list --json
    record ended-list list --json
    wait_for 20 "the other device's stream has ended" /usr/bin/grep -q '^ended' "$D/holder.txt"
    trap - EXIT
    # At once, as somebody who wants a fresh start would.
    project_open again
    project_live remote-again 3
    project_server server-again
    project_close closed
    project_over
    real_server loop ;;
  project-end-frozen)
    project_new endfrozen "$PROJECT_TABS"
    project_open first
    project_live remote 3
    project_server server
    pid=$(state pid)
    trap "kill -CONT $pid" EXIT
    # Before anything is asked.
    mark
    kill -STOP "$pid" || err "SIGSTOP"
    project_end frozen --force
    kill -CONT "$pid"
    wait_json 60 "Batty Beta reaches the server again" reached "not d.get('errors')" remote list --json
    ends_sent > "$D/frozen-sent.txt"
    project_server server-frozen
    # And as soon as the End goes out. What the server did by then is chance, so
    # remote-loop-check.py compares what was said with what runs.
    mark
    ( project_end midway --force ) &
    one=$!
    n=$(( SECONDS + 30 ))
    until [[ -n "$(ends_sent)" ]]; do (( SECONDS < n )) || err "timeout: Batty Beta sends the End"; sleep 0.05; done
    kill -STOP "$pid" || err "SIGSTOP"
    sleep 8
    kill -CONT "$pid"; trap - EXIT
    wait $one
    [[ -s "$D/midway.rc" ]] || err "timeout: the End was answered"
    wait_json 60 "Batty Beta reaches the server again" reached-again "not d.get('errors')" remote list --json
    ends_sent > "$D/midway-sent.txt"
    project_server server-midway
    project_over ;;
  project-commands)
    # The server types into the login shell, whose history keeps it. So never on a Mac
    # that somebody uses.
    [[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" == 1 ]] || err "refusing: only in the VM"
    second_device commands
    project_with_commands commands "echo ran >> '$STATE/typed-again'" "echo ran >> '$STATE/typed-again'" "echo ran >> '$STATE/typed-again'"
    project_file commands
    other_device_starts
    for n in 1 2 3; do wait_for 30 "the server has typed command $n" test -s "$project_dir/ran-$n"; done
    project_open first
    project_live remote 3
    project_close closed
    project_open again
    project_live remote-again 3
    project_server server-again
    project_close closed-again
    # A shell runs what was typed in its order, so once it has run this, it has run all that
    # Batty Beta may have typed.
    for one in $(/usr/bin/python3 -I -c 'import json, sys; print(*json.load(open(sys.argv[1]))["terminals"])' "$D/other.json"); do
      record_belfry "sent-$one" send "$one" "echo done > '$project_dir/done-$one'" --enter
      wait_for 30 "the shell of $one has run all that was typed" test -s "$project_dir/done-$one"
    done
    for n in 1 2 3; do /bin/cp "$project_dir/ran-$n" "$D/starts-$n.txt"; done
    print -r -- "{\"typedAgain\": $([[ -e "$STATE/typed-again" ]] && print true || print false)}" > "$D/typed.json"
    project_over
    real_server loop ;;
  esac
}

# The run's server restarts twice, with two Tabs on it: once while Batty Beta shows them, and
# once while it is closed. With a server of its own, so no other scenario loses a terminal.
server_restarts() {
  local n one behind=() front=()
  restart_offered || return 0
  [[ -z "$(state tab)" ]] || record left-tab tab close --tab "$(state tab)" --json
  real_server restart
  save_ready ready-0  # ready.json is that of the last server, which comes after it
  for n in 1 2; do
    new_terminal "behind-$n-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    behind=("$term" "$tab" "$dir")
    new_terminal "front-$n-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    front=("$term" "$tab" "$dir")
    say "$dir" 1
    wait_screen "started-$n" "$tab" "$dir"
    print -r -- "{\"behind\": [\"${behind[1]}\", \"${behind[2]}\"], \"front\": [\"${front[1]}\", \"${front[2]}\"]}" > "$D/ids-$n.json"
    record "before-$n" list --json
    record_belfry "server-before-$n" list --json
    (( n == 1 )) || quit_app
    mark
    server_restart $n
    for one in "${behind[3]}" "${front[3]}"; do
      wait_for 20 "the terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("pid", ""))' "$one/info.json")"
    done
    (( n == 1 )) || open_real
    for one in "${behind[1]}" "${front[1]}"; do wait_event 90 "the Tab says that its terminal is gone" "$one" "stopped: gone|isn't listening: over"; done
    # Whatever starts by itself, or tries again, does so in these seconds.
    sleep 10
    events "${behind[1]}" > "$D/events-behind-$n.txt"
    events "${front[1]}" > "$D/events-front-$n.txt"
    /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/grep -aF ":RemoteTerminalBridge] " | /usr/bin/grep -aE " create(d| answered when repeated)" > "$D/made-$n.txt"
    record "after-$n" list --json
    record "remote-$n" remote list --json
    record_belfry "server-after-$n" list --json
    /bin/cp "${behind[3]}/starts" "$D/starts-behind-$n.txt"
    /bin/cp "${front[3]}/starts" "$D/starts-front-$n.txt"
    record "closed-behind-$n" tab close --tab "${behind[2]}" --json
    record "closed-front-$n" tab close --tab "${front[2]}" --json
  done
  server_left
  real_server loop
}

# After a scenario that stopped, wherever that was: closes what the run opened, and the
# next one starts as the first one did, with a new server and the app open.
recover() {  # recover <scenario>
  local one
  D="$R/$1/recover"; /bin/mkdir -p "$D"
  [[ -n "$(app_pid)" ]] || open_real
  # A Session whose Tab the scenario didn't get to know.
  (( ! $+functions[find_opening] )) || find_opening
  if [[ -s "$OPENED" ]]; then
    for one in $(/bin/cat "$OPENED"); do tmo 20 "$CLI" tab close --tab "$one" --json < /dev/null > /dev/null 2>&1; done
    record left list --json
    WANT="$(/bin/cat "$OPENED")" test_json left "not {x['id'] for x in tabs()} & set(want.split())" || err "a Tab of the stopped scenario is still open"
  fi
  real_server loop
  print -r -- "{\"pid\": \"$(app_pid)\"}" > "$R/$1/recovered.json"
}

real_scenario() {
  local term tab dir since pid child child_tab child_dir limit seen back icon_from front_tab pane
  mark
  case "$1" in
  create)
    new_terminal first || return 0
    tell title "$dir" title loop-ready
    say "$dir" 3
    wait_screen screen "$tab" "$dir"
    wait_mine 20 remote
    WANT=$tab wait_json 20 "the Tab has the terminal's title" after "any(x['id'] == want and x['title'] == 'loop-ready' for x in tabs())" list --json
    record output remote output "$term" --json
    record_belfry on-server list --json
    /bin/cp "$dir/info.json" "$D/info.json"
    probe "$dir"
    events "$term" > "$D/events.txt"
    keep term "$term"; keep tab "$tab"; keep dir "$dir" ;;
  drop)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    mark
    relay_down
    wait_event 30 "the Tab notices the dropped connection" "$term" 'dropped; reconnect'
    say "$dir" 3
    record away remote list --json
    relay_up
    wait_event 60 "the Tab is live again" "$term" 'live as '
    wait_mine 20 remote
    say "$dir" 1
    wait_screen first-screen "$tab" "$dir"
    # Once more: now the Tab has an offset to go on from, and need not draw again.
    mark
    relay_down
    wait_event 30 "the Tab notices the second dropped connection" "$term" 'dropped; reconnect'
    say "$dir" 2
    relay_up
    wait_event 60 "the Tab is live after the second drop" "$term" 'live as '
    wait_mine 20 remote
    say "$dir" 1
    wait_screen screen "$tab" "$dir"
    events "$term" > "$D/events.txt"
    probe "$dir"
    record after list --json
    record_belfry server-after list --json ;;
  half-open)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    pid=$(state pid)
    mark
    trap "kill -CONT $pid" EXIT
    kill -STOP "$pid" || err "SIGSTOP"
    say "$dir" 2
    # The connection is open and nothing answers. Whether the app notices in time is
    # the result, so running out of time is an answer here.
    limit=$(( SECONDS + 30 )); seen=false
    while (( SECONDS < limit )); do event_seen "$term" 'RemoteTerminalBridge.* server silent' && { seen=true; break; }; sleep 1; done
    record ping ping
    kill -CONT "$pid"; trap - EXIT
    limit=$(( SECONDS + 20 )); back=false
    while (( SECONDS < limit )); do event_seen "$term" 'RemoteTerminalBridge.* server answers again' && { back=true; break; }; sleep 1; done
    print -r -- "{\"noticed\": $seen, \"answered\": $back}" > "$D/noticed.json"
    say "$dir" 1
    wait_screen screen "$tab" "$dir"
    wait_mine 60 remote
    probe "$dir"
    events "$term" > "$D/events.txt"
    record after list --json
    record_belfry server-after list --json ;;
  half-open-path)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    pid=$(state relay-ready)
    [[ "$pid" == <-> ]] || err "the relay's pid isn't known"
    mark
    # What is open now stays open and passes nothing; a new connection works.
    kill -USR1 "$pid" || err "SIGUSR1"
    say "$dir" 2
    wait_event 30 "the Tab notices that nothing answers" "$term" 'RemoteTerminalBridge.* server silent'
    wait_event 40 "the Tab is live again" "$term" 'RemoteTerminalBridge.* live as '
    wait_mine 20 remote
    say "$dir" 1
    wait_screen screen "$tab" "$dir"
    probe "$dir"
    events "$term" > "$D/events.txt"
    record after list --json
    record_belfry server-after list --json ;;
  relaunch)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    /bin/cp "$dir/info.json" "$D/info.json"
    quit_app
    say "$dir" 2
    mark
    open_real
    wait_mine 60 remote
    say "$dir" 1
    wait_screen screen "$tab" "$dir"
    wait_json 30 "the server has the last line" output "'loop-$(said "$dir")' in d.get('text', '')" remote output "$term" --json
    probe "$dir"
    kill -0 "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$dir/info.json")" && print -r -- '{"alive": true}' > "$D/shell.json"
    record after list --json
    record_belfry server-after list --json ;;
  relaunch-quick) relaunch_quick ;;
  requests)
    main_terminal
    # Another Session in front, with a Tab of this Mac. `batty new` would bring the
    # app to the front; its URL, opened in the background, doesn't.
    local elsewhere="$STATE/terminals/loop-elsewhere-$EPOCHSECONDS" elsewhere_tab
    /bin/mkdir -p "$elsewhere"
    opening "${elsewhere:t}"
    tmo 30 /usr/bin/open -g -a "$APP" "batty://session?path=$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$elsewhere")" || err "open of a second Session failed"
    WANT=${elsewhere:t} wait_json 30 "a second Session is in front" elsewhere \
      "[s for w in d['windows'] for s in w['sessions'] if s['id'] == w['selectedSessionID'] and s['path'].endswith('/' + want)]" list --json
    elsewhere_tab=$(/usr/bin/python3 -I "$HELPER" session-tab "$D/elsewhere.json" "${elsewhere:t}")
    [[ -n "$elsewhere_tab" ]] || err "the second Session has no Tab"
    opened "$elsewhere_tab"
    print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"otherTab\": \"$elsewhere_tab\", \"folder\": \"${elsewhere:t}\", \"work\": \"$dir/work\"}" > "$D/ids.json"
    print -r -- "{\"app\": \"Batty/$(tmo 20 "$CLI" --version < /dev/null)\", \"mac\": \"$(/usr/sbin/scutil --get ComputerName)\"}" > "$D/this-mac.json"
    inside id "$dir" id --json
    inside status "$dir" status --json
    inside ping "$dir" ping
    inside list "$dir" list --json
    inside info "$dir" session info --json
    inside belfry-attach "$dir" pane split --command "belfry attach nowhere"
    inside backgrounds "$dir" background list --set "Deep Space" --json
    inside reminders "$dir" reminder list --json
    inside notify "$dir" notify --title "Remote loop" --body "from a remote terminal" --json
    # A Session it wasn't asked from, and one that doesn't exist, get the same answer.
    inside other "$dir" session info --session "$(/usr/bin/python3 -I -c 'import json, sys
print(next(w["selectedSessionID"] for w in json.load(open(sys.argv[1]))["windows"] if sys.argv[2] in json.dumps(w)))' "$D/elsewhere.json" "$elsewhere_tab")" --json
    inside nowhere "$dir" session info --session 00000000-0000-4000-8000-000000000000 --json
    record here list --json
    record here-backgrounds background list --json
    record here-reminders reminder list --json
    record bells bell list --json
    record cleared bell clear --tab "$tab" --json
    record bells-after bell list --unread --json
    record_belfry server info "$term" --json
    record close tab close --tab "$elsewhere_tab" --json
    record after list --json ;;
  changes) changes ;;
  no-client)
    new_terminal "shown-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    inside shown "$dir" id --json
    record close tab close --tab "$tab" --json
    wait_detached closed
    inside unshown "$dir" id --json
    inside unshown-status "$dir" status --json
    inside unshown-ping "$dir" ping
    record attach remote attach "$term" --observe --json
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    opened "$tab"
    say "$dir" 1
    wait_screen watched "$tab" "$dir"
    inside observed "$dir" id --json
    inside observed-change "$dir" session rename Hijacked --json
    record_belfry server info "$term" --json
    record close-observer tab close --tab "$tab" --json
    record again remote attach "$term" --json
    tab=$(field again tabID)
    [[ -n "$tab" ]] || return 0
    opened "$tab"
    wait_mine 20 controlled
    inside back "$dir" id --json
    record close-again tab close --tab "$tab" --json
    drop_terminal ;;
  close-keeps)
    # What an agent may close never ends a terminal (#1331), also one that ⌘W would end.
    new_terminal "kept-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    unshown_front
    record_belfry server-before info "$term" --json
    record close tab close --tab "$tab" --json
    wait_detached closed
    record_belfry server-closed info "$term" --json
    # Again in the Session made here, so that no other one is closed.
    pane=$(/usr/bin/python3 -I -c 'import json, sys
def panes(node):
    if isinstance(node, dict):
        if isinstance(node.get("tabs"), list): yield node
        else: node = list(node.values())
    if isinstance(node, list):
        for one in node: yield from panes(one)
print(next((p["id"] for p in panes(json.load(open(sys.argv[1]))["windows"]) if sys.argv[2] in [t["id"] for t in p["tabs"]]), ""))' "$D/front.json" "$front_tab")
    [[ -n "$pane" ]] || err "the second Session has no Pane"
    record attach remote attach "$term" --pane "$pane" --json
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    opened "$tab"
    wait_mine 20 again
    record attached list --json
    record session-closed session close --session "$(field ids front)" --json
    wait_detached left
    record after list --json
    record_belfry server-left info "$term" --json
    events "$term" > "$D/events.txt"
    drop_terminal ;;
  child-request)
    main_terminal
    child_dir="$STATE/terminals/asking-child-$EPOCHSECONDS"
    /bin/mkdir -p "$child_dir/in" "$child_dir/work"
    creating tell created "$dir" run "$BELFRY" create --as-parent --json --cwd "$child_dir/work" -- /usr/bin/python3 -I "$HELPER" terminal "$child_dir"
    child=$(/usr/bin/python3 -I -c 'import json,sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])["id"])
except Exception: print("")' "$D/created.json")
    print -r -- "{\"parentTab\": \"$tab\", \"child\": \"$child\"}" > "$D/ids.json"
    [[ -n "$child" ]] || return 0
    wait_for 30 "the program in the new terminal runs" test -s "$child_dir/info.json"
    keep "said-${child_dir:t}" 0
    inside unshown "$child_dir" id --json
    WANT=$child wait_json 30 "Batty Beta lists the new terminal" listed "t(want)" remote list --json
    record attach remote attach "$child" --observe --json
    child_tab=$(field attach tabID)
    [[ -n "$child_tab" ]] || return 0
    opened "$child_tab"
    say "$child_dir" 1
    wait_screen watched "$child_tab" "$child_dir"
    inside observed "$child_dir" id --json
    record_belfry server info "$child" --json
    inside parent "$dir" id --json
    record terminate remote terminate "$child" --json
    wait_for 20 "the new terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$child_dir/info.json")" ;;
  show)
    new_terminal "showing-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    make_child shown-child || return 0
    record before list --json
    # 1. Refused, or there already: nothing opens.
    inside unknown "$dir" terminal show no-such-terminal --json
    inside itself "$dir" terminal show "$term" --json
    inside child-itself "$child_dir" terminal show "$child" --json
    inside none-left "$dir" terminal show no-such-terminal-1 no-such-terminal-2 --json
    inside partly "$dir" terminal show "$term" no-such-terminal "$term" --json
    # Nine different ids are one too many: refused by `batty` itself, so the server hears of nothing.
    record_belfry too-many-before info "$term" --json
    inside too-many "$dir" terminal show no-such-terminal-{1..9} --json
    record_belfry too-many-after info "$term" --json
    record quiet list --json
    # 2. The Tab is there with the answer; nobody clicks.
    inside shown "$dir" terminal show "$child" --reason "Remote loop reason" --json
    record during list --json
    WANT=$child unshown_until 20 during-remote "t(want).get('controlledHere')" record remote list --json || :
    child_tab=$(entry_tab shown)
    [[ -z "$child_tab" ]] || opened "$child_tab"
    inside again "$dir" terminal show "$child" --json
    record again-list list --json
    [[ -z "$child_tab" ]] || record close-child tab close --tab "$child_tab" --json
    WANT=$child wait_json 20 "nobody controls the other terminal" child-left "t(want).get('controlled') is False and not t(want).get('openTabID')" remote list --json
    # 3. Several, in a Pane beside this one: the child twice, one that isn't there, and the asking terminal.
    record several-before list --json
    inside several "$dir" terminal show "$child" no-such-terminal "$child" "$term" --split right --json
    record several-during list --json
    child_tab=$(entry_tab several)
    [[ -z "$child_tab" ]] || opened "$child_tab"
    record bells bell list --json
    [[ -z "$child_tab" ]] || record close-several tab close --tab "$child_tab" --json
    drop_child
    drop_terminal ;;
  terminal-show-front) terminal_show_front ;;
  split)
    new_terminal "splitting-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    split_dir="$STATE/terminals/split-$EPOCHSECONDS"
    /bin/mkdir -p "$split_dir"
    # It says where it runs, then waits for the scenario, two minutes at most.
    print -r -- '#!/bin/sh
echo loop-started
{ pwd -P; tty; } > ran.new; /bin/mv ran.new ran.txt
n=0; until test -e go || test $n -ge 600; do sleep 0.2; n=$((n + 1)); done
echo loop-ended
exit 7' > "$split_dir/run.sh"
    /bin/chmod 700 "$split_dir/run.sh"
    record before list --json
    # Nobody clicks: the Pane opens by itself.
    creating tell created "$dir" run "$CLI" pane split --vertical --cwd "$split_dir" --command "./run.sh" --json
    split=$(split_id created)
    print -r -- "{\"terminal\": \"$term\", \"tab\": \"$tab\", \"split\": \"$split\"}" > "$D/ids.json"
    [[ -n "$split" ]] || return 0
    wait_for 30 "the command in the new Pane runs" test -s "$split_dir/ran.txt"
    /usr/bin/python3 -I -c 'import json,os,sys
folder, tty = open(sys.argv[1] + "/ran.txt").read().split("\n")[:2]
print(json.dumps({"inFolder": folder == os.path.realpath(sys.argv[1]), "hasTerminal": tty.startswith("/dev/tty")}))' "$split_dir" > "$D/ran.json"
    record during-remote remote list --json
    split_tab=$(WANT=$split /usr/bin/python3 -I -c 'import json,os,sys
print(next((t.get("openTabID") or "" for t in json.load(open(sys.argv[1]))["terminals"] if t["id"] == os.environ["WANT"]), ""))' "$D/during-remote.json")
    [[ -z "$split_tab" ]] || opened "$split_tab"
    record during list --json
    record bells bell list --json
    inside running "$dir" pane state --pane "$split" --json
    inside output-running "$dir" pane output --pane "$split" --json
    inside output-not-its-own "$dir" pane output --pane "$term" --json
    inside still-runs "$dir" pane close --pane "$split" --json
    inside not-its-own "$dir" pane wait --pane "$term" --timeout 5 --json
    inside unknown "$dir" pane state --pane 00000000-0000-0000-0000-000000000000 --json
    : > "$split_dir/go"
    inside waited "$dir" pane wait --pane "$split" --timeout 60 --json
    inside ended "$dir" pane state --pane "$split" --json
    inside output-ended "$dir" pane output --pane "$split" --json
    # As locally, the Pane of a command that has ended stays with its output.
    record after list --json
    # Until the program that opened it closes it.
    inside closed "$dir" pane close --pane "$split" --json
    record left list --json
    record terminated-split remote terminate "$split" --json
    drop_terminal ;;
  split-wait) split_wait ;;
  tab-new) tab_new ;;
  view) view_pane ;;
  focus) focus_panes ;;
  dev-servers) dev_servers ;;
  session-new) new_session ;;
  closes) closing; closing_session ;;
  bells) own_bells ;;
  unshown) unshown ;;
  unshown-elsewhere) unshown_elsewhere ;;
  unshown-ended) unshown_ended ;;
  unshown-many) unshown_many ;;
  server-restart) server_restarts ;;
  project-*) project_scenario "$1" ;;
  child)
    main_terminal
    child_dir="$STATE/terminals/child-$EPOCHSECONDS"
    /bin/mkdir -p "$child_dir/in" "$child_dir/work"
    creating tell created "$dir" run "$BELFRY" create --as-parent --json --cwd "$child_dir/work" -- /usr/bin/python3 -I "$HELPER" terminal "$child_dir"
    child=$(/usr/bin/python3 -I -c 'import json,sys
try: print(json.loads(json.load(open(sys.argv[1]))["stdout"])["id"])
except Exception: print("")' "$D/created.json")
    print -r -- "{\"parent\": \"$term\", \"child\": \"$child\"}" > "$D/ids.json"
    [[ -n "$child" ]] || return 0
    wait_for 30 "the program in the new terminal runs" test -s "$child_dir/info.json"
    keep "said-${child_dir:t}" 0
    say "$child_dir" 3
    record_belfry on-server info "$child" --json
    WANT=$child wait_json 30 "Batty Beta lists the new terminal" listed "t(want)" remote list --json
    record controller remote attach "$child" --json
    record attach remote attach "$child" --observe --json
    child_tab=$(field attach tabID)
    [[ -n "$child_tab" ]] || return 0
    opened "$child_tab"
    wait_screen screen "$child_tab" "$child_dir"
    print -r -- "{\"lines\": $(said "$child_dir")}" > "$D/said.json"
    record remote remote list --json
    record after list --json
    record terminate remote terminate "$child" --json
    wait_for 20 "the new terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$child_dir/info.json")"
    record left remote list --json
    record left-tabs list --json ;;
  modes-late)
    main_terminal
    make_child editor || return 0
    say "$child_dir" 3
    # More than the 4 MiB that the server keeps, so what switched the screen is gone from there.
    tell editor "$child_dir" editor 5000000
    mark
    record attach remote attach "$child" --observe --json
    child_tab=$(field attach tabID)
    if [[ -n "$child_tab" ]]; then
      opened "$child_tab"
      wait_json 60 "the Tab shows the program's last screen" during "'editor-2' in d.get('lines', [])" pane output --tab "$child_tab" --json
      # Behind it is a main screen with nothing of the program on it.
      tell leave "$child_dir" leave
      say "$child_dir" 1
      wait_screen left "$child_tab" "$child_dir"
      events "$child" > "$D/events.txt"
    fi
    drop_child ;;
  control-named)
    second_device named
    main_terminal
    # Whatever fails, the next scenario has a server of its own again.
    make_child named || { real_server loop; return 0; }
    mark
    record attach remote attach "$child" --observe --json
    child_tab=$(field attach tabID)
    if [[ -n "$child_tab" ]]; then
      opened "$child_tab"
      wait_event 30 "the Tab observes" "$child" 'live as observer'
      hold "$STATE/second-client" holder "$child"
      trap "kill -TERM $holding 2>/dev/null" EXIT
      wait_event 20 "the Tab hears who has control" "$child" 'who has control: held'
      kill -TERM "$holding"; trap - EXIT
      wait_event 20 "the Tab hears that nobody has control" "$child" 'who has control: free'
      events "$child" > "$D/events.txt"
    fi
    drop_child
    real_server loop ;;
  needs-you)
    main_terminal
    make_child asking || return 0
    record before list --json
    record bells-before bell list --json
    # `remote set` on the main terminal makes the app ask its server at once.
    asks asked question
    record refresh remote set "$term" --add-tag loop-refresh --json
    await_icon 20 tint=accent
    record remote remote list --json
    record during list --json
    asks cleared none
    record refresh-cleared remote set "$term" --add-tag loop-refresh --json
    await_icon 20 tint=plain
    asks asked-again question
    record refresh-again remote set "$term" --add-tag loop-refresh --json
    await_icon 20 tint=accent
    icon_mark
    drop_child
    await_icon 20 tint=plain
    record bells bell list --json
    record after list --json
    save_icon ;;
  needs-you-alone)
    main_terminal
    make_child asking-alone || return 0
    icon_mark
    drop_terminal
    keep term ""
    # Those of the ended terminal come first, so that what follows is the poll's.
    await_icon 20 'active=0 '
    sleep 5
    record before list --json
    record bells-before bell list --json
    asks asked question
    await_icon 75 tint=accent
    asks cleared none
    await_icon 75 tint=plain
    record bells bell list --json
    record after list --json
    drop_child
    save_icon ;;
  ended)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    mark
    relay_down
    wait_event 30 "the Tab notices the dropped connection" "$term" 'dropped; reconnect'
    tell exit "$dir" exit 7
    record_belfry waited wait "$term" --exit --timeout 20 --json
    relay_up
    wait_event 60 "the Tab says that its terminal ended" "$term" 'ended while away|exited code='
    events "$term" > "$D/events.txt"
    record remote remote list --json
    record after list --json
    record_belfry server-after list --json
    record close tab close --tab "$tab" --json
    limit=$(( SECONDS + 20 ))
    while record_belfry forgotten list --json; do WANT=$term test_json forgotten "not t(want)" && break; (( SECONDS < limit )) || break; sleep 1; done
    keep term "" ;;
  server-back)
    main_terminal
    record before list --json
    record_belfry server-before list --json
    mark
    relay_down
    wait_event 30 "the Tab notices the dropped connection" "$term" 'dropped; reconnect'
    # Six tries, and then nothing but the network or the server brings it back.
    wait_event 110 "the Tab stops trying" "$term" 'unreachable; waiting for'
    say "$dir" 3
    record away remote list --json
    # `remote list` asks by itself, so only the app's own poll can wake the Tab.
    mark
    relay_up
    wait_event 130 "the Tab is live again by itself" "$term" 'live as '
    events "$term" > "$D/events.txt"
    wait_mine 20 remote
    say "$dir" 1
    wait_screen screen "$tab" "$dir"
    probe "$dir"
    record after list --json
    record_belfry server-after list --json ;;
  server-gone)
    main_terminal
    record before list --json
    pid=$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$dir/info.json")
    mark
    server_stop
    relay_down
    wait_event 30 "the Tab notices that the server is gone" "$term" 'dropped; reconnect|exited code=|ended while away'
    wait_event 110 "the Tab stops trying" "$term" 'unreachable; waiting for|exited code='
    events "$term" > "$D/events.txt"
    record ping ping
    record remote remote list --json
    record after list --json
    print -r -- "{\"home\": $([[ -e "$(state home)" ]] && print true || print false), \"shell\": $(terminal_ended "$pid" && print false || print true)}" > "$D/left.json"
    keep kind "" ; keep term "" ;;
  view-only)
    real_server view --permissions observeOthers,observeLocal
    dir="$STATE/terminals/local"
    /bin/mkdir -p "$dir/in" "$dir/work"
    creating record_belfry created create --json --cwd "$dir/work" -- /usr/bin/python3 -I "$HELPER" terminal "$dir"
    term=$(field created id)
    [[ -n "$term" ]] || err "belfry-beta create made no terminal"
    wait_for 30 "the program in the terminal runs" test -s "$dir/info.json"
    keep said-local 0
    say "$dir" 3
    WANT=$term wait_json 30 "Batty Beta lists the terminal" listed "t(want)" remote list --json
    record open remote open --server test-loop-view --cwd "$dir/work" --json -- /usr/bin/true
    record controller remote attach "$term" --json
    record attach remote attach "$term" --observe --json
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    opened "$tab"
    wait_screen screen "$tab" "$dir"
    print -r -- "{\"lines\": 3}" > "$D/said.json"
    record remote remote list --json
    record servers remote servers --json
    record after list --json
    record_belfry on-server list --json ;;
  *) print -r -- "GUEST-ERROR: unknown scenario '$1'"; exit 2 ;;
  esac
}

