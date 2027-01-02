# remote-loop-prompt-scenarios.zsh — real macOS permission prompts in Batty Beta's
# Bell Feed (#1354). Sourced by tools/vm-guest-remote.sh, only in the Tart guest, after
# remote-loop-scenarios.zsh, whose functions it uses. It only records;
# tools/remote-loop-check.py judges.
#
# It raises prompts with the Windows project's PromptLab and refuses them with its
# `prompt-ui`. The test server starts that project's `promptwatch` by itself. Batty is
# only asked (`batty bell list`), never clicked. Each scenario leaves:
#   phases.jsonl          when a state was reached, and for how many prompts Batty had
#                         sent a notification since the scenario began, by its log
#   bells-<phase>.json    the Bell Feed at that moment
#   bells.jsonl           the Feed's prompts each time they changed
#   snapshots-<n>.jsonl   what the server tells its clients, read beside Batty
#   notices.txt           Batty's own log lines about prompts
#
# A program is ended only by a pid that was noted when this file started it, or as the
# child of such a process, and with the start time it had then. Never by its name.
# tools/remote-loop-helper-selftest.py looks for that.

PROMPTS_KEY="co.sstools.Batty.promptAlerts"
LAB="$HOME/remote-loop/windows"
LAB_BIN="$HOME/verify-bin"
LABS="$HOME/remote-loop/labs"
LOGIN_DIR=/Users/Shared/remote-loop-login
LOGIN_LABEL=co.sstools.remote-loop.login
LOGIN_PLIST="/Library/LaunchAgents/$LOGIN_LABEL.plist"
# The account of the public base image, the same in every clone.
GUEST_PASSWORD=admin
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"
PROMPT_ROWS="[x for x in d['entries'] if (x.get('title') or '').startswith('macOS ')]"

# --- Setup ---------------------------------------------------------------------

in_front() { [[ "$(/usr/bin/stat -f %Su /dev/console)" == "$(/usr/bin/id -un)" ]]; }
desktop_is_up() { in_front && /bin/launchctl print "gui/$(/usr/bin/id -u)/com.apple.Dock.agent" | /usr/bin/grep -q 'state = running'; }
# The first screenshot in a clone raises macOS's question about it, which can take many
# seconds and would pass for a prompt. The answer outlasts a restart. Not with the Windows
# project's `scenario.sh prepare`, which also ends Safari by its name; here it may stay open.
asks_about_screenshots() { [[ "$(tmo 20 "$LAB_BIN/prompt-ui" read)" == *"private window picker"* ]]; }
no_question_about_screenshots() { ! asks_about_screenshots; }
prepare_screen() {
  tmo 20 /usr/sbin/screencapture -x "$HOME/remote-loop/prime.png" > /dev/null 2>&1
  wait_for 45 "macOS asks about screenshots" asks_about_screenshots
  tmo 20 "$LAB_BIN/prompt-ui" allow-screenshots > "$R/setup/prepare.log" 2>&1 || err "the question about screenshots: $(/usr/bin/tail -1 "$R/setup/prepare.log")"
  wait_for 10 "the question about screenshots is gone" no_question_about_screenshots
}

prompts_setup() {  # prompts_setup first|sip|again
  case "$1" in
  first)
    wait_for 120 "the guest's desktop is up" desktop_is_up
    /bin/mkdir -p "$LAB" "$LAB_BIN"
    /usr/bin/tar -xf "$SHARE/prompts/windows.tar" -C "$LAB" && /bin/cp -R "$SHARE"/prompts/bin/* "$LAB_BIN/" || err "copy the prompt tools"
    prepare_screen
    { /usr/bin/sudo -n /bin/mkdir -p /usr/local/bin && /usr/bin/sudo -n /usr/bin/install -m 755 "$LAB_BIN/promptwatch" "$LAB_BIN/login-type" /usr/local/bin/; } || err "install promptwatch"
    # Only while SIP is off can this be written. Without it `login-type` may be unable to
    # type, which prompts-switch then says.
    /usr/bin/sudo -n /usr/bin/sqlite3 "$TCC_DB" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags) VALUES
      ('kTCCServicePostEvent', '/usr/local/bin/login-type', 1, 2, 4, 1, 'UNUSED', 0), ('kTCCServiceAccessibility', '/usr/local/bin/login-type', 1, 2, 4, 1, 'UNUSED', 0);" \
      > "$R/setup/login-grant.log" 2>&1
    print -r -- "exit $?" >> "$R/setup/login-grant.log" ;;
  sip)
    # Without SIP macOS never asks about folders. csrutil wants the account, on a terminal.
    tmo 100 /usr/bin/expect -c '
      set timeout 60
      spawn sudo /usr/bin/csrutil enable
      expect {
        "y/n" { send "y\r"; exp_continue }
        "Authorized user" { send "admin\r"; exp_continue }
        "Password" { send "admin\r"; exp_continue }
        timeout { exit 1 }
        eof
      }
      exit [lindex [wait] 3]' > "$R/setup/csrutil.log" 2>&1 < /dev/null || err "csrutil enable failed (setup/csrutil.log)" ;;
  again)
    wait_for 120 "the guest's desktop is up" desktop_is_up
    [[ "$(/usr/bin/csrutil status)" == *"status: enabled."* ]] || err "SIP is still off after the restart" ;;
  *) err "unknown prompts step '$1'" ;;
  esac
}

prompts_switch() { /usr/bin/defaults write "$BUNDLE_ID" "$PROMPTS_KEY" -bool "$1" || err "defaults write"; }

# --- What the server says, and what Batty shows --------------------------------

# A file for each server process, so that a line of the one before it is never taken for news.
snapshots_start() {
  snapshots="$D/snapshots-$(( ++snapshot_files )).jsonl"
  # With the key that was paired: the data services are for devices, also on this Mac.
  BELFRY_CLIENT_HOME="$STATE/client" "$BELFRY" data prompts --socket "$(state socket)" > "$snapshots" 2>> "$D/snapshots.err" < /dev/null &
  snapshots_pid=$!
}
bells_start() {
  /usr/bin/python3 -I "$HELPER" bells "$CLI" "$D/bells.jsonl" > /dev/null 2>> "$D/bells.err" < /dev/null &
  bells_pid=$!
}
# Only for a pid from `$!`.
end_own() { [[ -z "$1" ]] || { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }; return 0; }
snapshots_stop() { end_own "$snapshots_pid"; snapshots_pid=""; }
bells_stop() { end_own "$bells_pid"; bells_pid=""; }
# Also when a scenario stops half way.
prompts_end() {
  snapshots_stop; bells_stop
  /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" 2>/dev/null | /usr/bin/grep -aE 'PromptAlerts\] ' > "$D/notices.txt"
  return 0
}

server_shows() { /usr/bin/tail -n 1 "$snapshots" > "$D/server-now.json" && test_json server-now "(lambda p, s: $1)(d['data']['prompts'], d['data'])"; }
# server_says <secs> <state in words> <expression>: of the newest snapshot `s` and its prompts
# `p`. Without the real prompt there is nothing to judge, so a timeout stops the scenario.
server_says() { wait_for "$1" "the server says: $2" server_shows "$3"; }
LOOKS="s['watcher'] == 'running' and s.get('complete') is not False"

# The Bell Feed as <name>.json. Asked again, because it changes nothing and macOS can hold the
# app up while nothing is drawn: behind a lock, or behind the login window. The checker sees
# the last answer's exit code.
feed() { local try; for try in 1 2 3; do save "$1" "$CLI" bell list --json && return 0; sleep 1; done; return 0; }

# bells_until <secs> <how many> [<word>...]: waits for that many prompts in the Feed and for
# each word in one of them. What doesn't come is an answer, for the checker.
bells_until() {
  local deadline=$(( SECONDS + $1 )) count=$2; shift 2
  local WANT="${(j:|:)@}"
  while :; do
    feed bells-now
    test_json bells-now "(lambda e, words: len(e) == $count and all(any(w in x['title'] for x in e) for w in words))($PROMPT_ROWS, [w for w in want.split('|') if w])" && return 0
    (( SECONDS < deadline )) || return 0
    sleep 0.5
  done
}

rings() { /usr/bin/tail -c "+$(( since + 1 ))" "$STREAM" | /usr/bin/sed -nE 's/.*PromptAlerts\] one notification for ([0-9]+) permission prompts.*/\1/p' | /usr/bin/awk '{ n += $1 } END { print n + 0 }'; }
phase() {
  feed "bells-$1"
  printf '{"phase": "%s", "at": %.3f, "rings": %d}\n' "$1" "$EPOCHREALTIME" "$(rings)" >> "$D/phases.jsonl"
}
# The details come up to 2 s after the prompt, and the notification 4 s after it at the latest.
settled() { sleep 7; phase "$1"; }

# --- Prompts ---------------------------------------------------------------------

# A process is its pid and its start time, so that a pid that macOS gave away again isn't taken for it.
started_at() { local -a words=( $(LC_ALL=C /bin/ps -o lstart= -p "$1" 2>/dev/null) ); print -r -- "$words"; }
is_still() { [[ "$1" == <-> && -n "$2" && "$(started_at "$1")" == "$2" ]]; }  # is_still <pid> <start time>
end_noted() { ! is_still "$1" "$2" || kill -TERM "$1" 2>/dev/null; return 0; }
children() {  # children <pid>: a line `<pid> <start time>` for each
  local child started
  for child in $(/bin/ps -A -o pid=,ppid= | /usr/bin/awk -v parent="$1" '$2 == parent { print $1 }'); do
    started=$(started_at "$child")
    [[ -z "$started" ]] || print -r -- "$child $started"
  done
}

lab() {  # lab <kind>: PromptLab asks, and waits for its answer
  local pid
  ( cd "$LAB" && exec /bin/bash scripts/guest/promptlab.sh "$1" ) >> "$D/lab-$1.log" 2>&1 < /dev/null &
  pid=$!
  # In a file, for the next scenario when this one stops half way.
  print -r -- "$pid $(started_at "$pid")" >> "$LABS"
}
labs_left() {
  local pid started
  [[ -e "$LABS" ]] || return 0
  while read -r pid started; do ! is_still "$pid" "$started" || print -r -- "$pid $started"; done < "$LABS"
}
lab_over() { [[ -z "$(labs_left)" ]]; }
wait_over() { local deadline=$(( SECONDS + $1 )); until lab_over; do (( SECONDS < deadline )) || return 1; sleep 0.5; done; }
# The script takes the signal once the program that it waits for is over, so its child is ended
# too. On its way out it ends PromptLab, by the pid that PromptLab wrote into its log.
end_labs() {
  local one child
  for one in "${(@f)$(labs_left)}"; do
    [[ -n "$one" ]] || continue
    print -r -- "promptlab.sh doesn't end by itself: $one" >> "$D/dismiss.log"
    end_noted "${one%% *}" "${one#* }"
    for child in "${(@f)$(children "${one%% *}")}"; do [[ -z "$child" ]] || end_noted "${child%% *}" "${child#* }"; done
  done
}
no_prompt() {
  local all
  all=$(tmo 20 "$LAB_BIN/windows" --json) && [[ -n "$all" ]] || return 1
  ! print -r -- "$all" | /usr/bin/jq -e 'any(.[]; .bundleID | IN("com.apple.UserNotificationCenter", "com.apple.SecurityAgent"))' > /dev/null
}
# Refuses every prompt on the screen and has macOS forget the answers.
refuse_all() {
  local tries=12
  until no_prompt; do
    (( tries-- > 0 )) || err "the prompts on the guest's screen don't go away"
    tmo 20 "$LAB_BIN/prompt-ui" dismiss >> "$D/dismiss.log" 2>&1
    sleep 0.7
  done
  wait_over 10 || { end_labs; wait_over 20 || err "PromptLab's script doesn't end"; }
  /bin/rm -f "$LABS"
  { tmo 20 /usr/bin/tccutil reset All co.sstools.PromptLab; tmo 20 /usr/bin/tccutil reset SystemPolicyDesktopFolder; } > /dev/null 2>&1
  return 0
}
answered_all() {  # the prompts are refused at the server: the last phase of a scenario
  refuse_all
  server_says 20 "no prompt is open" "p == [] and $LOOKS"
  bells_until 20 0
  settled gone
}

prompts_on_at_server() {
  record_belfry prompts-state prompts --json
  test_json prompts-state "d['enabled'] is True" && return 0
  # It wants a person in a terminal. This server is the run's own, in a VM.
  print -r -- 'set timeout 30
spawn -noecho {*}$argv
expect eof
exit [lindex [wait] 3]' > "$STATE/terminal.exp"
  tmo 40 /usr/bin/expect -f "$STATE/terminal.exp" -- "$BELFRY" prompts on --socket "$(state socket)" > "$D/prompts-on.log" 2>&1 < /dev/null
  record_belfry prompts-state prompts --json
  test_json prompts-state "d['enabled'] is True" || err "the server's prompts can't be turned on: $(/usr/bin/tail -1 "$D/prompts-on.log")"
}

prompts_ready() {
  [[ "$(/usr/bin/defaults read "$BUNDLE_ID" "$PROMPTS_KEY" 2>/dev/null)" == 1 ]] || err "the switch for permission prompts is off"
  refuse_all
  prompts_on_at_server
  snapshots_start
  server_says 30 "it looks, and no prompt is open" "p == [] and $LOOKS"
  # Batty follows only a server that a Tab is open on.
  main_terminal
  bells_start
  bells_until 20 0
  phase ready
}

# --- Scenarios ---------------------------------------------------------------------

prompts_app() {
  prompts_ready
  lab camera
  server_says 40 "the camera prompt, with its details" "len(p) == 1 and p[0]['kind'] == 'camera' and p[0].get('confidence') == 'certain' and p[0].get('appName') == 'PromptLab'"
  bells_until 15 1 camera PromptLab
  settled shown
  answered_all
}

prompts_terminal() {
  local ls_term ls_tab
  prompts_ready
  record open remote open --cwd "$HOME" --json -- /bin/ls "$HOME/Desktop"
  ls_term=$(field open terminalID); ls_tab=$(field open tabID)
  [[ -n "$ls_term" && -n "$ls_tab" ]] || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  opened "$ls_tab"
  WANT=$ls_term server_says 40 "the folder prompt, from that terminal" "len(p) == 1 and p[0]['kind'] == 'folder' and p[0].get('programName') == 'ls' and p[0].get('terminalID') == want"
  bells_until 15 1 Desktop
  settled shown
  answered_all
  record close tab close --tab "$ls_tab" --json
}

prompts_two() {
  prompts_ready
  lab keychain
  server_says 40 "the keychain prompt" "len(p) == 1 and p[0]['kind'] == 'keychain' and p[0].get('programName')"
  lab local-network
  server_says 70 "the local network prompt as well" "sorted(x['kind'] for x in p) == ['keychain', 'local-network'] and all(x.get('programName') or x.get('appName') for x in p)"
  bells_until 15 2 keychain "local network"
  settled shown
  answered_all
}

# The promptwatch that this run's own server started: `<pid> <start time>` of the one child of the
# server's noted pid that is it. Nothing when there is none, or more than one.
watch_child() {
  local one
  local -a found
  for one in "${(@f)$(children "$(state pid)")}"; do
    [[ -n "$one" && "$(/bin/ps -o comm= -p "${one%% *}" 2>/dev/null)" == (*/|)promptwatch ]] && found+=( "$one" )
  done
  (( ${#found} != 1 )) || print -r -- "$found[1]"
}
new_watch() { local now=$(watch_child); [[ -n "$now" && "$now" != "$1" ]]; }
prompts_restart() {
  local old old_tab is_there="len(p) == 1 and p[0]['kind'] == 'contacts' and $LOOKS"
  prompts_ready
  restart_offered || err "this Belfry can't start its test server again"
  lab contacts
  server_says 40 "the contacts prompt, with its details" "$is_there and p[0].get('appName') == 'PromptLab'"
  bells_until 15 1 contacts PromptLab
  settled shown
  snapshots_stop
  old_tab=$(state tab)
  server_restart 1
  record_belfry prompts-after prompts --json
  snapshots_start
  server_says 60 "the prompt again, after its restart" "$is_there"
  bells_until 60 1 contacts
  settled server-back
  # Its terminals are gone. With a new one Batty has a reason to follow the server.
  new_terminal "again-$EPOCHSECONDS" || err "remote open made no terminal: $(/usr/bin/head -c 200 "$D/open.json")"
  keep term "$term"; keep tab "$tab"; keep dir "$dir"
  record left-tab tab close --tab "$old_tab" --json
  bells_until 30 1 contacts
  settled tab-open
  old=$(watch_child)
  [[ -n "$old" ]] || err "the server has no promptwatch of its own"
  end_noted "${old%% *}" "${old#* }"
  wait_for 40 "the server starts promptwatch again" new_watch "$old"
  print -r -- "server $(state pid); ended: $old; now: $(watch_child)" > "$D/promptwatch.txt"
  sleep 5
  server_says 30 "the prompt again, after promptwatch's restart" "$is_there"
  bells_until 15 1 contacts
  settled watch-back
  answered_all
}

prompts_off() {
  prompts_ready
  bells_stop
  quit_app
  prompts_switch NO
  open_real
  term=$(state term) wait_mine 60 off-remote
  bells_start
  lab camera
  server_says 40 "the camera prompt" "len(p) == 1 and p[0]['kind'] == 'camera' and p[0].get('appName') == 'PromptLab'"
  sleep 15
  phase off
  # The same prompt with the switch on: so it was the switch that kept it out.
  bells_stop
  quit_app
  prompts_switch YES
  open_real
  term=$(state term) wait_mine 60 on-remote
  bells_start
  bells_until 30 1 camera PromptLab
  settled on-again
  answered_all
}

# The Windows project's own way to lock a screen that needs no password afterwards.
lab_call() {
  TEST_OUT="$D" PATH="$LAB_BIN:$PATH" tmo 60 /bin/bash -c 'source "$1/scripts/guest/test-lib.sh" && "$2"' bash "$LAB" "$1" >> "$D/lock.log" 2>&1 < /dev/null \
    || err "$1: $(/usr/bin/tail -1 "$D/lock.log")"
}
prompts_lock() {
  prompts_ready
  lab calendar
  server_says 40 "the calendar prompt" "len(p) == 1 and p[0]['kind'] == 'calendar' and p[0].get('appName') == 'PromptLab'"
  bells_until 15 1 calendar PromptLab
  settled shown
  lab_call display_off
  sleep 20
  phase locked
  lab_call display_on
  sleep 5
  settled unlocked
  answered_all
}

login_do() {  # login_do <word> <argument>: one line for login-type, and its answer
  local n=1 deadline=$(( SECONDS + 15 ))
  while [[ -e "$LOGIN_DIR/in/$n" ]]; do (( n++ )); done
  print -r -- "$*" > "$LOGIN_DIR/new" && /bin/mv "$LOGIN_DIR/new" "$LOGIN_DIR/in/$n"
  until [[ -e "$LOGIN_DIR/out/$n" ]]; do (( SECONDS < deadline )) || return 1; sleep 0.2; done
  print -r -- "$1: $(/bin/cat "$LOGIN_DIR/out/$n")" >> "$D/login.log"
}
login_ready() {  # waits for login-type at the login window, and has it started when macOS didn't
  local try deadline
  for try in 1 2; do
    deadline=$(( SECONDS + 15 ))
    while (( SECONDS < deadline )); do [[ -s "$LOGIN_DIR/started" ]] && return 0; sleep 0.5; done
    (( try == 2 )) || /usr/bin/sudo -n /bin/launchctl bootstrap loginwindow "$LOGIN_PLIST" >> "$D/login.log" 2>&1
  done
  return 1
}
# The guest's own user comes back to the front. What the window looks like isn't known
# beforehand, so several ways are tried; login.log says what was there.
log_in() {
  local way one deadline
  login_ready || { print -r -- "login-type didn't start at the login window" >> "$D/login.log"; return 1; }
  /bin/cat "$LOGIN_DIR/started" >> "$D/login.log"
  for way in "fill $GUEST_PASSWORD|look all|press login" "look all|fill $GUEST_PASSWORD|key 36" "look all|press $(/usr/bin/id -un)|look all|fill $GUEST_PASSWORD|key 36" "key 36|look all|text $GUEST_PASSWORD|key 36" \
    "key 53|look all|text $GUEST_PASSWORD|key 36" "text $(/usr/bin/id -un)|key 48|text $GUEST_PASSWORD|key 36|look all"; do
    for one in "${(@s:|:)way}"; do login_do ${(z)one}; sleep 1.5; done
    deadline=$(( SECONDS + 15 ))
    while (( SECONDS < deadline )); do in_front && return 0; sleep 0.5; done
  done
  return 1
}
prompts_switch_away() {
  prompts_ready
  # macOS ends a camera prompt when its session goes behind, and keeps one of the keychain.
  lab keychain
  server_says 40 "the keychain prompt" "len(p) == 1 and p[0]['kind'] == 'keychain' and p[0].get('programName')"
  bells_until 15 1 keychain
  settled shown
  /bin/mkdir "$LOGIN_DIR" "$LOGIN_DIR/in" "$LOGIN_DIR/out" || err "the login window's folder was there already"
  print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>Label</key><string>$LOGIN_LABEL</string>
<key>ProgramArguments</key><array><string>/usr/local/bin/login-type</string><string>$LOGIN_DIR</string></array>
<key>LimitLoadToSessionType</key><string>LoginWindow</string>
<key>RunAtLoad</key><true/>
</dict></plist>" > "$D/login.plist"
  /usr/bin/sudo -n /usr/bin/install -o root -g wheel -m 644 "$D/login.plist" "$LOGIN_PLIST" || err "install the login window's agent"
  tmo 20 "$LAB_BIN/vm-screen" switch || err "vm-screen switch"
  server_says 30 "another session is in front" "s.get('complete') is False and s.get('reason') == 'session-not-in-front'"
  sleep 20
  phase away
  if ! log_in; then
    print -r -- '{"back": false}' > "$D/back.json"
    return 0
  fi
  server_says 30 "it looks again" "$LOOKS"
  sleep 3
  if server_shows "len(p) == 1 and p[0]['kind'] == 'keychain'"; then
    print -r -- '{"back": true, "open": true}' > "$D/back.json"
  else
    print -r -- '{"back": true, "open": false}' > "$D/back.json"
  fi
  settled back
  answered_all
}

prompt_scenario() {
  local term tab dir since snapshots snapshots_pid bells_pid
  local -i snapshot_files=0
  mark
  {
    case "$1" in
    prompts-app) prompts_app ;;
    prompts-terminal) prompts_terminal ;;
    prompts-two) prompts_two ;;
    prompts-restart) prompts_restart ;;
    prompts-off) prompts_off ;;
    prompts-lock) prompts_lock ;;
    prompts-switch) prompts_switch_away ;;
    *) print -r -- "GUEST-ERROR: unknown scenario '$1'"; exit 2 ;;
    esac
  } always {
    prompts_end
  }
}
