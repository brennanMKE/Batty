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
#   app_pid, quit_app, open_real   the app, opened as a user would
#   server_start <test-server arguments...>, server_stop
#                      its ready line goes to $STATE/ready.json, stderr to server.err
#   server_allowed     after the ready line is read: err unless it may be used
#   relay_up, relay_down
#   helpers_start      BattyGateway with BELFRY_CLIENT_HOME=$STATE/client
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
# answer, not an error; only a call that never returns stops the step.
record() {
  local name=$1 rc; shift
  save "$name" "$CLI" "$@"; rc=$?
  (( rc != 142 )) || err "timeout: batty ${*[1,2]} gave no answer in 45 s ($name)"
  return 0
}

# save <name> <command...>: its output and exit code, for anything but `batty`.
save() {
  local name=$1 rc; shift
  tmo 45 "$@" > "$D/$name.json" 2> "$D/$name.err" < /dev/null
  rc=$?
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
  local deadline=$(( SECONDS + $1 )) state=$2 name=$3 expr=$4; shift 4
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

# real_server <kind> [<test-server arguments>...]: a new server in a home of its
# own, paired through the relay into a new client folder, and Batty Beta open with it.
real_server() {
  local kind=$1 home; shift
  quit_app
  relay_down
  server_stop
  /bin/rm -rf "$STATE"
  /bin/mkdir -m 700 -p "$STATE" "$STATE/client" "$STATE/terminals"
  server_start --json --instance "test-loop-$kind" "$@"
  wait_for 30 "the test server is ready" /usr/bin/grep -q '}$' "$STATE/ready.json"
  for f in address port pin socket pid home pairingCode; do
    keep $f "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$STATE/ready.json" $f)"
  done
  /usr/bin/python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1])); d.pop("pairingCode"); d.pop("pairingCodes", None); print(json.dumps(d))' "$STATE/ready.json" > "$D/ready.json"
  server_allowed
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

# new_terminal <name>: `remote open` with the terminal program. Sets term, tab and dir.
new_terminal() {
  local deadline=$(( SECONDS + 90 ))
  dir="$STATE/terminals/$1"
  /bin/mkdir -p "$dir/in" "$dir/work"
  # A limit refuses before anything is made, so only that is asked again.
  while record open remote open --cwd "$dir/work" --json -- /usr/bin/python3 -I "$HELPER" terminal "$dir"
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
wait_drawn() { wait_event 60 "the Tab has drawn its terminal" "$term" 'shown on the stream it listened on|live as [a-z]+ \((rebuild|append|gap)'; }

wait_mine() {  # wait_mine <secs> <name>: the Tab controls the terminal again
  WANT=$term wait_json $1 "the Tab controls its terminal again" "$2" "t(want).get('controlledHere') is True and t(want).get('openTabID')" remote list --json
}

# --- Requests from the program in the terminal (#1051, #1047) -------------------
#
# Nobody clicks here, and nothing may answer a question for the user.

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
last_request() { /usr/bin/python3 -I -c 'import json, sys
try: print(json.load(open(sys.argv[1]))["clientRequests"]["requests"][-1]["id"])
except Exception: print("")' "$D/$1.json"; }

# ask <name> [<batty args...>]: a question, left open; without arguments a Project with
# every option. Returns once the app has it, or has answered it already, which the
# checker then says.
PROJECT="Remote Loop Project"
ask() {
  ask_for "$1" project create --from-session --name "$PROJECT" --color amber --symbol-name envelope.fill \
    --background-set "Deep Space" --background-image "Orbit at Sunrise" --opacity 60 --shared --json
}
ask_for() {  # ask_for <name> <batty args...>: the same for any question
  local name=$1; shift
  record_belfry "$name-before" info "$term" --json
  tell "$name-started" "$dir" start "$name" "$CLI" "$@"
  WANT=$(last_request "$name-before") wait_server 20 "the app has the question '$name'" "$name-sent" "$term" \
    "[(r['id'] != want, r['stage'] != 'delivered') for r in d['clientRequests']['requests'][-1:]] == [(True, True)]"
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
answered() {  # answered <secs> <name>: the program's question has ended; its answer is <name>.json
  wait_for $1 "the program's question '$2' ended" test -s "$dir/started/$2.json"
  /bin/cp "$dir/started/$2.json" "$D/$2.json"
}
unanswered() { print -r -- "{\"open\": $([[ -e "$dir/started/$1.json" ]] && print false || print true)}" > "$D/$1-open.json"; }
# Only the app's own word that the terminal has no Tab, since the server hears of it later.
wait_detached() { WANT=$term wait_json 20 "nobody controls the terminal" "$1" "t(want).get('controlled') is False and not t(want).get('openTabID')" remote list --json; }
drop_terminal() {
  record terminated remote terminate "$term" --json
  wait_for 20 "the terminal's program has ended" terminal_ended "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$dir/info.json")"
}

# --- Tabs that nobody has looked at since a relaunch (#1253) ---------------------
#
# Belfry's own word counts for who controls a terminal and what grid it has. A state
# that doesn't come is the result here, so these waits end quietly.

unshown_until() {  # unshown_until <secs> <name> <expression> <record function> <args...>
  local deadline=$(( SECONDS + $1 )) name=$2 expr=$3 how=$4; shift 4
  while :; do
    "$how" "$name" "$@"
    test_json "$name" "$expr" && return 0
    (( SECONDS < deadline )) || return 1
    sleep 1
  done
}

# A new Session with a Tab of this Mac in front, so a relaunch shows that one and not
# the terminal's. `batty new` would bring the app forward; its URL doesn't.
unshown_front() {
  local folder="$STATE/terminals/front-$EPOCHSECONDS"
  /bin/mkdir -p "$folder"
  opening "${folder:t}"
  tmo 30 /usr/bin/open -g -a "$APP" "batty://session?path=$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$folder")" || err "open of a second Session failed"
  WANT=${folder:t} wait_json 30 "a second Session is in front" front \
    "[s for w in d['windows'] for s in w['sessions'] if s['id'] == w['selectedSessionID'] and s['path'].endswith('/' + want)]" list --json
  front_tab=$(/usr/bin/python3 -I "$HELPER" session-tab "$D/front.json" "${folder:t}")
  [[ -n "$front_tab" ]] || err "the second Session has no Tab"
  opened "$front_tab"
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
  # The Tab that the other scenarios share belongs to the server that ends now.
  [[ -z "$(state tab)" ]] || record left-tab tab close --tab "$(state tab)" --json
  real_server elsewhere --devices 2 --permissions controlOwn,observeOthers,controlOthers,logs
  # The codes work in their order; the first was Batty Beta's.
  /bin/mkdir -m 700 "$second"
  /usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["pairingCodes"][1])' "$STATE/ready.json" \
    | BELFRY_CLIENT_HOME="$second" tmo 40 "$BELFRY" hosts pair "127.0.0.1:$RELAY_PORT" --pin - --key-pin "$(state pin)" --json > "$D/second.json" 2> "$D/second.err" \
    || err "pairing the second device failed: $(/usr/bin/tail -1 "$D/second.err")"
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

# A question that is open when the Tab is shown for the first time stays open. In a
# terminal of its own, so that no other scenario meets what the question leaves.
unshown_question() {
  local front_tab
  new_terminal "unseen-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  wait_mine 20 mine
  say "$dir" 2
  wait_screen started "$tab" "$dir"
  unshown_front
  quit_app
  mark
  open_real
  # Without control nobody would hear a question, and that is the result.
  unshown_until 30 server-after "d.get('controller')" record_belfry info "$term" --json || { record after list --json; unshown_show; record close tab close --tab "$tab" --json; drop_terminal; return 0; }
  record after list --json
  ask_for question session rename Hijacked --json
  say "$dir" 1
  inside second "$dir" session rename Hijacked --json
  record_belfry kept-before info "$term" --json
  unshown_show
  wait_drawn
  record_belfry kept-after info "$term" --json
  # `busy` is the app's word that the question is still open there too.
  inside third "$dir" session rename Hijacked --json
  unanswered question
  say "$dir" 1
  wait_screen screen "$tab" "$dir"
  probe "$dir"
  events "$term" > "$D/events.txt"
  record close tab close --tab "$tab" --json
  answered 30 question
  record_belfry question-server info "$term" --json
  record end list --json
  drop_terminal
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
  local term tab dir since pid child child_tab child_dir limit seen back icon_from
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
    inside list "$dir" list --json
    inside info "$dir" session info --json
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
  ask-dropped)
    new_terminal "dropped-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    record before list --json
    record projects-before project list --json
    # 1. The connection drops while the question is open.
    ask dropped
    inside dropped-second "$dir" session rename Hijacked --json
    mark
    relay_down
    answered 30 dropped
    record_belfry dropped-server info "$term" --json
    relay_up
    wait_event 60 "the Tab is live again" "$term" 'live as '
    wait_mine 20 back
    # 2. The server stops answering, with a new question open, and goes on.
    ask frozen
    inside frozen-second "$dir" session rename Hijacked --json
    pid=$(state pid)
    trap "kill -CONT $pid" EXIT
    kill -STOP "$pid" || err "SIGSTOP"
    inside frozen-id "$dir" id --json
    kill -CONT "$pid"; trap - EXIT
    inside thawed-second "$dir" session rename Hijacked --json
    unanswered frozen
    # 3. The Tab is closed with that question still open.
    record close tab close --tab "$tab" --json
    answered 30 frozen
    record_belfry frozen-server info "$term" --json
    wait_detached left
    record after list --json
    record projects-after project list --json
    drop_terminal ;;
  ask-unanswered)
    new_terminal "unanswered-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    record before list --json
    record projects-before project list --json
    ask question
    inside second "$dir" session rename Hijacked --json
    answered 150 question
    record_belfry question-server info "$term" --json
    # The program has its answer, but the user can still decide.
    inside third "$dir" session rename Hijacked --json
    record close tab close --tab "$tab" --json
    wait_detached left
    # Shown again, it takes a new question, so the old one is gone.
    record attach remote attach "$term" --json
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    opened "$tab"
    wait_mine 20 again
    ask fresh
    inside fresh-second "$dir" session rename Hijacked --json
    unanswered fresh
    record close-again tab close --tab "$tab" --json
    answered 30 fresh
    record_belfry fresh-server info "$term" --json
    record after list --json
    record projects-after project list --json
    drop_terminal ;;
  no-client)
    new_terminal "shown-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    inside shown "$dir" id --json
    record close tab close --tab "$tab" --json
    wait_detached closed
    inside unshown "$dir" id --json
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
  show-ask)
    new_terminal "showing-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    make_child shown-child || return 0
    record before list --json
    # 1. Answered without asking anybody.
    inside unknown "$dir" terminal show no-such-terminal --reason "Remote loop reason" --json
    inside itself "$dir" terminal show "$term" --json
    inside child-itself "$child_dir" terminal show "$child" --json
    record quiet-bells bell list --json
    # 2. A question that stays open. Nothing opens, and there is room for no other.
    ask_for asked terminal show "$child" --reason "Remote loop reason" --json
    inside second "$dir" terminal show "$child" --json
    inside second-change "$dir" session rename Hijacked --json
    unanswered asked
    record during list --json
    record during-remote remote list --json
    record bells bell list --json
    record_belfry child-server info "$child" --json
    # 3. The Tab goes, and the question with it.
    record close tab close --tab "$tab" --json
    answered 30 asked
    record_belfry asked-server info "$term" --json
    wait_detached left
    record after list --json
    drop_child
    drop_terminal ;;
  show-unanswered)
    new_terminal "waiting-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
    wait_mine 20 mine
    make_child waiting-child || return 0
    record before list --json
    ask_for question terminal show "$child" --reason "Remote loop reason" --json
    answered 150 question
    record_belfry question-server info "$term" --json
    # The program has its answer, but the user can still decide.
    inside third "$dir" terminal show "$child" --json
    record during list --json
    record close tab close --tab "$tab" --json
    wait_detached left
    record after list --json
    drop_child
    drop_terminal ;;
  unshown) unshown ;;
  unshown-elsewhere) unshown_elsewhere ;;
  unshown-many) unshown_many ;;
  unshown-question) unshown_question ;;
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

