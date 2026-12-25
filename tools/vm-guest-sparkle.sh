#!/bin/zsh
# vm-guest-sparkle.sh — runs INSIDE the Tart guest only (called by
# tools/run-sparkle-update-vm.sh through `tart exec`). One step per call:
#
#   setup               install A, guest-only Gatekeeper change, feed server,
#                       opt-in, broker and BattyHost agents, log capture
#   launch <mode>       open A with BATTY_BETA_SPARKLE_AUTO=<mode>, wait for
#                       `sparkle-auto: armed` and `batty ping`; `plain` opens A
#                       without the hook and waits for the ping only
#   populate [full]     Sessions, splits, Tabs, a Project, running processes;
#                       `full` adds Session s4 with two exiter Tabs (x42, x43)
#                       and a far-future Reminder on s3 (#0726 D6, #0808)
#   populate-load <n>   n more commanded Tabs over 8 Sessions: fill scripts
#                       and one background `yes` (#0726 D5)
#   soak <minutes>      sample host and app RSS every 30 s into rss.csv
#   snapshot <name>     write ~/results/<name>/
#   trigger <mode> [downgrade]
#                       post the #0714 check notification and follow the update
#   mismatch, recover   protocol mismatch through hostProtocolVersionOverride
#   swap-unexec, recover-exec
#                       install B by hand with a non-executable BattyHost, then
#                       make it executable again (#0726 D4)
#   app-crash           kill -9 the app and reopen it
#   host-kill <SIG>     kill the BattyHost with KILL or SEGV, then new Tabs
#   stale-host          quit the app, put an ad-hoc signed copy of BattyHost
#                       under the host label, reopen the app and let it
#                       replace the copy (#0965)
#   collect             split the log stream, crash reports, defaults
#
# Every command that can block is bounded (perl alarm) and every wait polls a
# file, a pid or the log stream up to a bound. Exit 0 on success; any other exit prints one
# `GUEST-ERROR: <detail>` line, which the host runner turns into its ERROR.

set -u

# Inside a function zsh sets $0 to the function name, so keep the script path.
SELF="${0:A}"

APP="/Applications/Batty Beta.app"
CLI="$APP/Contents/Resources/bin/batty"
SHARE="/Volumes/My Shared Files/run"
R="$HOME/results"
S="$HOME/sparkle"
STREAM="$R/logs/stream.log"
BUNDLE_ID="co.sstools.Batty.beta"
OPT_IN_KEY="co.sstools.Batty.keepTerminalsRunningWhenBattyQuits"
CHECK_NOTIFICATION="co.sstools.Batty.beta.sparkle-auto.check"
FEED_PORT=47912
AGENT_DIR="$HOME/Library/Application Support/BattyUITests/agents"
uid="$(/usr/bin/id -u)"

err() { print -r -- "GUEST-ERROR: $*"; exit 3; }
note() { print -r -- "== $(date '+%H:%M:%S') $*"; }
tmo() { local s=$1; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' -- "$s" "$@"; }
now() { date '+%Y-%m-%d %H:%M:%S'; }
feed_requests() { /usr/bin/awk '/GET \/appcast.xml/ { n++ } END { print n + 0 }' "$R/logs/feed-server.log" 2>/dev/null || print 0; }
stream_size() { [[ -f "$STREAM" ]] && /usr/bin/stat -f %z "$STREAM" || print 0; }

# wait_log <offset> <secs> <regex>: prints the first matching line written
# after byte <offset>; returns 1 at the bound.
wait_log() {
  local off=$1 secs=$2 re=$3 deadline=$(( SECONDS + $2 )) line
  while (( SECONDS < deadline )); do
    line=$(/usr/bin/tail -c +$(( off + 1 )) "$STREAM" 2>/dev/null | /usr/bin/grep -E -m1 -- "$re")
    [[ -n "$line" ]] && { print -r -- "$line"; return 0; }
    sleep 1
  done
  return 1
}

wait_pid_exit() {
  local pid=$1 deadline=$(( SECONDS + $2 ))
  while kill -0 "$pid" 2>/dev/null; do (( SECONDS < deadline )) || return 1; sleep 1; done
  return 0
}

# Evidence for an app that won't quit: what's on screen and where it waits.
stuck() {
  tmo 20 /usr/sbin/screencapture -x "$R/screenshot-stuck.png" 2>/dev/null
  tmo 30 /usr/bin/sample "$1" 3 -file "$R/sample-stuck.txt" >/dev/null 2>&1
}

app_pid() { /usr/bin/pgrep -x "Batty Beta" | /usr/bin/head -1; }
app_version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null; }

wait_ping() {
  local deadline=$(( SECONDS + $1 ))
  until tmo 10 "$CLI" ping >/dev/null 2>&1; do (( SECONDS < deadline )) || return 1; sleep 2; done
}

app_quit() {  # app_quit <secs>: osascript quit; 0 when the app exited in time
  local pid; pid=$(app_pid)
  [[ -n "$pid" ]] || return 0
  tmo 30 /usr/bin/osascript -e "tell application id \"$BUNDLE_ID\" to quit" || return 1
  wait_pid_exit "$pid" "$1" || { stuck "$pid"; return 1; }
}

# reopen <name-of-time-file>: open the installed app, wait for a new pid, a
# `restore:` line and the ping.
reopen() {
  local old=$(app_pid) off=$(stream_size) deadline=$(( SECONDS + 120 )) pid
  now > "$R/$1"
  tmo 30 /usr/bin/open -a "$APP" || err "reopen failed"
  until pid=$(app_pid) && [[ -n "$pid" && "$pid" != "$old" ]]; do
    (( SECONDS < deadline )) || err "timeout: no Batty Beta pid after reopen"
    sleep 1
  done
  wait_log $off 90 "restore:" >/dev/null || print -r -- "WARNING: no restore: line within 90s"
  wait_ping 60 || err "batty ping failed after reopen"
}

# finish_after <name>: snapshot, then let the counter run 3 more lines.
finish_after() {
  /bin/zsh "$SELF" snapshot "$1" || err "snapshot $1 failed"
  local at=$(/usr/bin/tail -1 "$R/$1/counter.txt" 2>/dev/null) deadline=$(( SECONDS + 30 ))
  while (( $(/usr/bin/tail -1 "$S/counter.txt" 2>/dev/null || print 0) < ${at:-0} + 3 )) && (( SECONDS < deadline )); do sleep 1; done
  /bin/cp "$S/counter.txt" "$R/$1/counter-final.txt"
}

host_pid() { /usr/bin/pgrep -x BattyHost | /usr/bin/head -1; }
pids_alive() { local p n=0; for p in "$@"; do kill -0 "$p" 2>/dev/null && (( n++ )); done; print $n; }

json_field() { /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }

write_agent() {  # write_agent <label> <plist-path> <extra xml> <program args...>
  local label=$1 plist=$2 extra=$3; shift 3
  local args="" a
  for a in "$@"; do args+="<string>${a//&/&amp;}</string>"; done
  /bin/mkdir -p "${plist:h}"
  print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>$args</array>
$extra
</dict></plist>" > "$plist"
  tmo 20 /bin/launchctl bootout "gui/$uid/$label" </dev/null >/dev/null 2>&1
  tmo 20 /bin/launchctl bootstrap "gui/$uid" "$plist" </dev/null
}

[[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" == "1" ]] || { print -r -- "GUEST-ERROR: refusing: not a VM guest"; exit 1; }

step="${1:-}"; shift || true

case "$step" in
setup)
  /bin/mkdir -p "$R/logs" "$R/crashes" "$S/feed" "$S/pids" "$S/bin" "$S/project" "$S/s2" "$S/s3" "$S/tools"
  exec > >(/usr/bin/tee -a "$R/setup.log") 2>&1
  note "sw_vers"; /usr/bin/sw_vers
  /bin/cp "$SHARE"/tools/*.sh "$S/tools/"

  note "log capture"
  write_agent co.sstools.sparkle-test.logstream "$AGENT_DIR/co.sstools.sparkle-test.logstream.plist" \
    "<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>$STREAM</string><key>StandardErrorPath</key><string>$R/logs/stream.err</string>" \
    /usr/bin/log stream --level info --style compact \
    --predicate "subsystem == \"$BUNDLE_ID\" OR process == \"BattyHost\" OR subsystem BEGINSWITH \"org.sparkle-project\" OR eventMessage CONTAINS \"-67065\"" \
    || err "log stream agent failed"
  deadline=$(( SECONDS + 30 ))
  until [[ -s "$STREAM" ]]; do (( SECONDS < deadline )) || break; sleep 1; done

  note "install A"
  tmo 120 /usr/bin/ditto -x -k "$SHARE/A.zip" /Applications || err "unzip A failed"
  /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null
  note "Gatekeeper (guest only)"
  tmo 20 /usr/bin/sudo -n /usr/sbin/spctl --global-disable; print -r -- "spctl --global-disable rc=$?"
  tmo 20 /usr/sbin/spctl --status
  tmo 30 /usr/bin/codesign -dvvv "$APP"
  tmo 30 /usr/bin/codesign -dvvv "$APP/Contents/Resources/bin/BattyHost"

  note "feed server"
  /bin/cp "$SHARE/appcast.xml" "$S/feed/appcast.xml" || err "copy feed failed"
  /bin/cp "$SHARE/B.dmg" "$S/feed/" || err "copy feed failed"
  write_agent co.sstools.sparkle-test.feed "$AGENT_DIR/co.sstools.sparkle-test.feed.plist" \
    "<key>RunAtLoad</key><true/><key>StandardErrorPath</key><string>$R/logs/feed-server.log</string>" \
    /usr/bin/python3 -m http.server $FEED_PORT --bind 127.0.0.1 --directory "$S/feed" || err "feed agent failed"
  ok=0
  for i in {1..20}; do tmo 5 /usr/bin/curl -sf -o /dev/null "http://127.0.0.1:$FEED_PORT/appcast.xml" && { ok=1; break; }; sleep 1; done
  (( ok )) || err "feed server did not answer"

  note "opt-in"
  /usr/bin/defaults write "$BUNDLE_ID" "$OPT_IN_KEY" -bool YES

  note "broker"
  tmo 90 /bin/zsh "$S/tools/vm-guest-broker.sh" "$APP" "$R/broker-diagnostics.log" </dev/null
  print -r -- "broker bootstrap rc=$?"

  note "BattyHost agent"
  {
    src=( "$APP"/Contents/Library/LaunchAgents/*.host.plist(N) )
    (( ${#src} )) || err "no embedded host plist"
    label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$src[1]")
    services=$(/usr/bin/plutil -extract MachServices xml1 -o - "$src[1]" | /usr/bin/sed -n '/<dict>/,/<\/dict>/p')
    write_agent "$label" "$AGENT_DIR/$label.plist" \
      "<key>MachServices</key>$services<key>ProcessType</key><string>Interactive</string><key>AbandonProcessGroup</key><true/>" \
      "$APP/Contents/Resources/bin/BattyHost" || err "BattyHost agent bootstrap failed"
    /bin/cat "$AGENT_DIR/$label.plist"
    tmo 20 /bin/launchctl print "gui/$uid/$label"
  } > "$R/host-agent.log" 2>&1 || err "BattyHost agent (see host-agent.log)"
  exit 0
  ;;

launch)
  mode="${1:?mode}"
  off=$(stream_size)
  print -r -- "$off" > "$R/launch-offset.txt"
  feed_requests > "$R/feed-requests.txt"
  # confirmQuit stays at its default in every mode: with every Tab a helper
  # Tab (#0805) and Reminders restored (#0808), "Quit Batty?" must not appear
  # on the onquit harness quit either; `trigger onquit` fails as quit-alert if
  # the app doesn't exit.
  /usr/bin/defaults delete "$BUNDLE_ID" co.sstools.Batty.confirmQuit 2>/dev/null
  if [[ "$mode" == plain ]]; then
    tmo 30 /usr/bin/open -a "$APP" || err "open A failed"
    wait_ping 90 || err "batty ping failed after launch"
    print -r -- "launched pid=$(app_pid) mode=plain"
    exit 0
  fi
  tmo 30 /usr/bin/open --env "BATTY_BETA_SPARKLE_AUTO=$mode" -a "$APP" || err "open A failed"
  if ! line=$(wait_log $off 60 "sparkle-auto: (armed mode=|start failed|ignored:)"); then
    [[ -n "$(app_pid)" ]] || {
      tmo 60 /usr/bin/log show --last 5m --predicate 'subsystem == "com.apple.syspolicy"' > "$R/logs/syspolicy.log" 2>&1
      err "A did not launch: Gatekeeper?"
    }
    err "no sparkle-auto: armed line within 60s"
  fi
  [[ "$line" == *"armed mode=$mode"* ]] || err "sparkle-auto: ${line##*sparkle-auto: }"
  wait_ping 60 || err "batty ping failed after launch"
  print -r -- "launched pid=$(app_pid) mode=$mode"
  ;;

populate)
  exec >> "$R/populate.log" 2>&1
  print -r -- '#!/bin/zsh
print $$ > ~/sparkle/pids/$1
print -r -- "$1 $$" >> ~/results/launches.txt
print SPARKLE-MARK-$1
exec /bin/zsh -il' > "$S/bin/mark"
  print -r -- '#!/bin/zsh
print $$ > ~/sparkle/pids/counter
print -r -- "counter $$" >> ~/results/launches.txt
n=0
while :; do (( n++ )); print $n >> ~/sparkle/counter.txt; print $n; sleep 1; done' > "$S/bin/counter"
  /bin/chmod +x "$S/bin/mark" "$S/bin/counter"
  /usr/bin/python3 -c '
import struct, sys, zlib
w = h = 64
raw = b"".join(b"\x00" + bytes([40, 90, 160]) * w for _ in range(h))
def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
' "$S/bg.png"
  c() { note "batty $*"; local out; out=$(tmo 30 "$CLI" "$@") || err "batty $1 $2 failed: $out"; print -r -- "$out"; REPLY="$out"; }
  c project create --name SparkleTest --path "$S/project" --symbol hammer --background-file "$S/bg.png" --opacity 30 --terminal-opacity 70 --json
  c project open SparkleTest --json; p1=$(print -r -- "$REPLY" | json_field paneID)
  c pane split --pane "$p1" -c "$S/bin/mark p1b" --json
  c tab new --pane "$p1" -c "$S/bin/counter" --json
  c new "$S/s2" --json; p2=$(print -r -- "$REPLY" | json_field paneID)
  c pane split --vertical --pane "$p2" -c "$S/bin/mark s2b" --json
  c tab new --pane "$p2" -c "$S/bin/mark s2c" --json
  c tab new --pane "$p2" -c "$S/bin/mark s2d" --json
  c new "$S/s3" --json; p3=$(print -r -- "$REPLY" | json_field paneID); s3=$(print -r -- "$REPLY" | json_field sessionID)
  c tab new --pane "$p3" --json
  if [[ "${1:-}" == full ]]; then
    /bin/mkdir -p "$R/exitpids" "$R/exittabs" "$S/gates" "$S/s4"
    # exiter <label> <code> <gate> <delay>: exits <code> <delay> s after the gate file appears.
    print -r -- '#!/bin/zsh
print $$ > ~/results/exitpids/$1
print -r -- "$1 $$" >> ~/results/launches.txt
print SPARKLE-EXITER-$1
until [[ -e ~/sparkle/gates/$3 ]]; do sleep 0.2; done
sleep $4
exit $2' > "$S/bin/exiter"
    /bin/chmod +x "$S/bin/exiter"
    c new "$S/s4" --json; p4=$(print -r -- "$REPLY" | json_field paneID); s4=$(print -r -- "$REPLY" | json_field sessionID)
    c tab new --pane "$p4" -c "$S/bin/exiter x42 42 resumed 0" --json
    print -r -- "$(print -r -- "$REPLY" | json_field tabID) 42" > "$R/exittabs/x42"
    c tab new --pane "$p4" -c "$S/bin/exiter x43 43 replaced 0" --json
    print -r -- "$(print -r -- "$REPLY" | json_field tabID) 43" > "$R/exittabs/x43"
    c session remind "sparkle-reminder" --session "$s3" --in 24h --json
    print -r -- "$s3" > "$R/reminder-session.txt"
    c session focus "$s4"
  fi
  deadline=$(( SECONDS + 90 ))
  while :; do
    n=$(/usr/bin/tail -1 "$S/counter.txt" 2>/dev/null)
    [[ -s $S/pids/p1b && -s $S/pids/s2b && -s $S/pids/s2c && -s $S/pids/s2d && -s $S/pids/counter && ${n:-0} -ge 3 ]] \
      && { [[ "${1:-}" != full ]] || [[ -s $R/exitpids/x42 && -s $R/exitpids/x43 ]]; } && break
    (( SECONDS < deadline )) || err "populate: shells did not start (see populate.log)"
    sleep 1
  done
  print -r -- "populated"
  ;;

snapshot)
  name="${1:?name}"; d="$R/$name"; /bin/mkdir -p "$d"
  layout="$HOME/Library/Application Support/Batty Beta/terminal-layout.json"
  # The app writes the layout on a timer: wait until it lists every Tab the
  # app reports, so the snapshot is never a half-written baseline.
  deadline=$(( SECONDS + 60 ))
  while :; do
    tmo 20 "$CLI" list --json > "$d/topology.json" 2>&1
    want=$(/usr/bin/python3 -c '
import json, sys
def tabs(n):
    if isinstance(n, dict): return (len(n["tabs"]) if isinstance(n.get("tabs"), list) else 0) + sum(tabs(v) for k, v in n.items() if k != "tabs")
    if isinstance(n, list): return sum(tabs(v) for v in n)
    return 0
try: print(tabs(json.load(open(sys.argv[1]))), tabs(json.load(open(sys.argv[2]))))
except Exception: print("0 -1")
' "$d/topology.json" "$layout")
    [[ "${want% *}" == "${want#* }" && "${want% *}" != 0 ]] && break
    (( SECONDS < deadline )) || { print -r -- "layout tabs/topology tabs: $want" > "$d/layout-wait.txt"; break; }
    sleep 2
  done
  /bin/cp "$layout" "$d/terminal-layout.json" 2>/dev/null
  /bin/ps -A -o pid=,ppid=,pgid=,stat=,tty=,lstart=,comm= > "$d/ps.txt"
  tmo 20 /bin/launchctl print "gui/$uid/co.sstools.Batty.beta.broker" 2>/dev/null </dev/null \
    | /usr/bin/sed -n 's/^[[:space:]]*pid = //p' | /usr/bin/head -1 > "$d/broker-pid.txt"
  : > "$d/host.txt"
  for p in $(/usr/bin/pgrep -x BattyHost); do
    print -r -- "pid=$p" >> "$d/host.txt"
    tmo 20 /usr/bin/codesign -dvvv "$p" >> "$d/host.txt" 2>&1 || print -r -- "codesign of running pid $p failed rc=$?" >> "$d/host.txt"
  done
  tmo 20 /usr/bin/codesign -dvvv "$APP/Contents/Resources/bin/BattyHost" > "$d/codesign-disk.txt" 2>&1
  print -r -- "pid=$(app_pid)
version=$(app_version)" > "$d/app.txt"
  /bin/cp -R "$S/pids" "$d/" 2>/dev/null
  /bin/cp "$S/counter.txt" "$d/counter.txt" 2>/dev/null
  tmo 20 "$CLI" reminder list --json > "$d/reminders.json" 2>&1
  # Scenarios without a Sparkle trigger read their logs from the baseline on.
  [[ "$name" == baseline ]] && now > "$R/trigger-time.txt"
  tmo 20 /usr/sbin/screencapture -x "$d/screenshot-$name.png" 2>/dev/null
  print -r -- "snapshot $name written"
  ;;

trigger)
  mode="${1:?mode}"; variant="${2:-}"
  if [[ "$variant" == downgrade ]]; then
    # B's own answer to the probe the old host sends, from the feed's B.dmg.
    mnt="$S/bprobe"; /bin/mkdir -p "$mnt"
    if tmo 60 /usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$mnt" "$S/feed/B.dmg" >/dev/null 2>&1; then
      tmo 20 "$mnt/Batty Beta.app/Contents/Resources/bin/BattyHost" --handoff-versions > "$R/b-probe.txt" 2>&1
      tmo 60 /usr/bin/hdiutil detach "$mnt" >/dev/null 2>&1
    else
      print -r -- "hdiutil attach failed" > "$R/b-probe.txt"
    fi
  fi
  base_pid=$(/usr/bin/sed -n 's/^pid=//p' "$R/baseline/app.txt")
  [[ -n "$base_pid" ]] || err "no baseline app pid"
  off=$(stream_size)
  now > "$R/trigger-time.txt"
  feed_requests >> "$R/feed-requests.txt"
  launch_off=$(<"$R/launch-offset.txt") || err "no launch offset"
  /usr/bin/tail -c +$(( launch_off + 1 )) "$STREAM" | /usr/bin/grep -q -- "sparkle-auto: update found" \
    && err "sparkle-auto: update found before the trigger"
  if [[ -d "$R/exittabs" ]]; then
    # Gates for the exiter Tabs: x43 exits around the exec, x42 right after
    # the new host image resumes, before B attaches.
    wo=$off
    /usr/bin/nohup /bin/zsh -c '
      deadline=$(( SECONDS + 300 ))
      while (( SECONDS < deadline )); do
        t=$(/usr/bin/tail -c +$(( $2 + 1 )) "$1")
        [[ "$t" == *"replacement detected"* ]] && : >> ~/sparkle/gates/replaced
        [[ "$t" == *"resumed from handoff"* ]] && { : >> ~/sparkle/gates/resumed; exit 0; }
        sleep 0.1
      done' gate "$STREAM" "$wo" </dev/null >/dev/null 2>&1 &!
  fi
  tmo 20 /usr/bin/osascript -l JavaScript -e "ObjC.import(\"Foundation\"); \$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(\"$CHECK_NOTIFICATION\", \$(), \$(), true)" \
    || err "posting the check notification failed"
  if [[ "$mode" == relaunch ]]; then
    line=$(wait_log $off 180 "sparkle-auto: (installing and relaunching|error:|check ignored)") || err "timeout: sparkle-auto: installing and relaunching"
    [[ "$line" == *"installing and relaunching"* ]] || err "sparkle: ${line##*sparkle-auto: }"
    wait_pid_exit "$base_pid" 120 || { stuck "$base_pid"; err "timeout: A (pid $base_pid) did not exit"; }
  else
    line=$(wait_log $off 180 "sparkle-auto: (staged for install on quit|error:|check ignored)") || err "timeout: sparkle-auto: staged for install on quit"
    [[ "$line" == *"staged for install on quit"* ]] || err "sparkle: ${line##*sparkle-auto: }"
    qs=$SECONDS
    tmo 30 /usr/bin/osascript -e "tell application id \"$BUNDLE_ID\" to quit" || err "quit A"
    if ! wait_pid_exit "$base_pid" 120; then
      stuck "$base_pid"
      print -r -- "stuck" > "$R/quit.txt"
      err "quit-alert: A (pid $base_pid) did not exit after quit with confirmQuit at its default (see screenshot-stuck.png)"
    fi
    print -r -- "exited secs=$(( SECONDS - qs ))" > "$R/quit.txt"
    deadline=$(( SECONDS + 180 ))
    want=$(/usr/bin/sed -n 's/.*sparkle:version="\([0-9]*\)".*/\1/p' "$S/feed/appcast.xml" | /usr/bin/head -1)
    until [[ "$(app_version)" == "$want" ]] && ! /usr/bin/pgrep -x Autoupdate >/dev/null; do
      (( SECONDS < deadline )) || err "timeout: install on quit (version $(app_version), want $want)"
      sleep 2
    done
    off=$(stream_size)
    tmo 30 /usr/bin/open -a "$APP" || err "reopen failed"
  fi
  deadline=$(( SECONDS + 120 ))
  until new_pid=$(app_pid) && [[ -n "$new_pid" && "$new_pid" != "$base_pid" ]]; do
    (( SECONDS < deadline )) || err "timeout: no new Batty Beta pid"
    sleep 1
  done
  wait_log $off 90 "restore:" >/dev/null || print -r -- "WARNING: no restore: line within 90s"
  /bin/mkdir -p "$R/after"
  # A broker still running the replaced binary is a failure (#0719): restart it
  # once only so the after snapshot, which needs the CLI, can still be taken.
  if wait_ping 60; then
    print -r -- "fresh" > "$R/after/broker.txt"
  else
    print -r -- "FAIL-MARK: broker-stale"
    print -r -- "broker-stale" > "$R/after/broker.txt"
    tmo 20 /bin/launchctl kickstart -k "gui/$uid/co.sstools.Batty.beta.broker" </dev/null
    wait_ping 60 || err "batty ping failed after the update (broker restarted once)"
  fi
  # The app reports `exited while away` only when a Tab's bridge starts, on
  # its first viewport, so show each exiter Tab before collecting. A failure
  # here is left for the exit-status check to report.
  if [[ -d "$R/exittabs" ]]; then
    for f in "$R/exittabs"/*(N); do
      read -r xtab xcode < "$f"
      off=$(stream_size)
      note "batty tab focus $xtab (${f:t})"
      if ! out=$(tmo 30 "$CLI" tab focus "$xtab" 2>&1); then
        print -r -- "WARNING: tab focus ${f:t} failed: $out"
      elif ! wait_log $off 15 "exited while away tab=$xtab" >/dev/null; then
        print -r -- "WARNING: no 'exited while away tab=$xtab' within 15s of focusing ${f:t}"
      fi
    done
  fi
  finish_after after
  /bin/cp "$S/counter.txt" "$R/counter-final.txt"
  print -r -- "trigger $mode done: new pid $new_pid"
  ;;

populate-load)
  n="${1:?tab count}"
  exec >> "$R/populate.log" 2>&1
  /bin/mkdir -p "$S/load" "$S/fill-done"
  # fill <label>: keeps its pid (exec), after writing far more than the 2 MiB ring.
  print -r -- '#!/bin/zsh
print $$ > ~/sparkle/pids/$1
/usr/bin/seq 1 2000000
: > ~/sparkle/fill-done/$1
exec /bin/zsh -il' > "$S/bin/fill"
  print -r -- '#!/bin/zsh
print $$ > ~/results/yes-pid.txt
exec /usr/bin/yes' > "$S/bin/yes-tab"
  /bin/chmod +x "$S/bin/fill" "$S/bin/yes-tab"
  i=0; panes=()
  for k in {1..8}; do
    /bin/mkdir -p "$S/load/l$k"
    out=$(tmo 30 "$CLI" new "$S/load/l$k" --json) || err "batty new l$k failed: $out"
    panes+=("$(print -r -- "$out" | json_field paneID)")
  done
  while (( i < n )); do
    pane=${panes[$(( i % 8 + 1 ))]}
    if (( i == n - 1 )); then
      out=$(tmo 30 "$CLI" tab new --pane "$pane" --background -c "$S/bin/yes-tab" --json) || err "tab new yes failed: $out"
    else
      out=$(tmo 30 "$CLI" tab new --pane "$pane" -c "$S/bin/fill f$i" --json) || err "tab new f$i failed: $out"
    fi
    (( i++ ))
  done
  deadline=$(( SECONDS + 300 ))
  until (( $(/bin/ls "$S/fill-done" | /usr/bin/wc -l) >= n - 1 )) && [[ -s "$R/yes-pid.txt" ]]; do
    (( SECONDS < deadline )) || err "populate-load: $(/bin/ls "$S/fill-done" | /usr/bin/wc -l | tr -d ' ') of $(( n - 1 )) fill Tabs done"
    sleep 2
  done
  print -r -- "load populated: $n Tabs"
  ;;

soak)
  minutes="${1:?minutes}"
  print -r -- "epoch,host_kb,app_kb" > "$R/rss.csv"
  end=$(( SECONDS + minutes * 60 ))
  while :; do
    print -r -- "$(date +%s),$(/bin/ps -o rss= -p "$(host_pid)" 2>/dev/null | tr -d ' '),$(/bin/ps -o rss= -p "$(app_pid)" 2>/dev/null | tr -d ' ')" >> "$R/rss.csv"
    (( SECONDS < end )) || break
    sleep 30
  done
  print -r -- "soaked $minutes min"
  ;;

mismatch)
  # Restored Tabs fall back in-process here, so "Quit Batty?" would be legitimate.
  /usr/bin/defaults write "$BUNDLE_ID" co.sstools.Batty.confirmQuit -bool NO
  app_quit 120 || err "quit before the mismatch launch"
  /usr/bin/defaults write "$BUNDLE_ID" co.sstools.Batty.hostProtocolVersionOverride -int 2
  off=$(stream_size)
  tmo 30 /usr/bin/open -a "$APP" || err "open with the override failed"
  wait_ping 90 || err "batty ping failed with the override"
  wait_log $off 60 "helper protocol mismatch" >/dev/null || print -r -- "WARNING: no helper protocol mismatch line within 60s"
  out=$(tmo 30 "$CLI" new "$S/s3" --json) || err "batty new (mismatch) failed: $out"
  out=$(tmo 30 "$CLI" tab new --pane "$(print -r -- "$out" | json_field paneID)" -c "$S/bin/mark mm1" --json) || err "tab new mm1 failed: $out"
  deadline=$(( SECONDS + 30 )); until [[ -s "$S/pids/mm1" ]]; do (( SECONDS < deadline )) || err "mm1 did not start"; sleep 1; done
  sleep 10
  /bin/zsh "$SELF" snapshot mismatch || err "snapshot mismatch failed"
  if tmo 10 "$CLI" ping >/dev/null 2>&1; then print -r -- ok > "$R/mismatch/ping.txt"; else print -r -- failed > "$R/mismatch/ping.txt"; fi
  print -r -- "mismatch done"
  ;;

recover)
  app_quit 120 || err "quit with the override"
  /usr/bin/defaults delete "$BUNDLE_ID" co.sstools.Batty.hostProtocolVersionOverride 2>/dev/null
  /usr/bin/defaults delete "$BUNDLE_ID" co.sstools.Batty.confirmQuit 2>/dev/null
  reopen recover-time.txt
  finish_after after
  print -r -- "recovered"
  ;;

swap-unexec)
  app_quit 120 || err "quit A before the swap"
  mnt="$S/bmount"; /bin/mkdir -p "$mnt" "$S/stage"
  tmo 60 /usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$mnt" "$S/feed/B.dmg" >/dev/null || err "hdiutil attach B.dmg"
  /bin/rm -rf "$S/stage/Batty Beta.app"
  tmo 120 /usr/bin/ditto "$mnt/Batty Beta.app" "$S/stage/Batty Beta.app" || err "ditto B"
  tmo 60 /usr/bin/hdiutil detach "$mnt" >/dev/null 2>&1
  /bin/chmod -x "$S/stage/Batty Beta.app/Contents/Resources/bin/BattyHost" || err "chmod -x"
  now > "$R/swap-time.txt"
  /bin/mv "$APP" "$S/stage/A-old.app" || err "move A aside"
  /bin/mv "$S/stage/Batty Beta.app" "$APP" || err "move B in"
  sleep 30
  tmo 30 /usr/bin/open -a "$APP" || err "open B failed"
  wait_ping 90 || err "batty ping failed after opening B"
  /bin/zsh "$SELF" snapshot stuck || err "snapshot stuck failed"
  print -r -- "swapped"
  ;;

recover-exec)
  now > "$R/recover-time.txt"
  off=$(stream_size)
  /bin/chmod +x "$APP/Contents/Resources/bin/BattyHost" || err "chmod +x"
  wait_log $off 90 "resumed from handoff" >/dev/null || print -r -- "WARNING: no resumed from handoff within 90s"
  /usr/bin/defaults write "$BUNDLE_ID" co.sstools.Batty.confirmQuit -bool NO
  app_quit 120 || err "quit B"
  /usr/bin/defaults delete "$BUNDLE_ID" co.sstools.Batty.confirmQuit 2>/dev/null
  reopen reopen-time.txt
  finish_after after
  print -r -- "recovered exec"
  ;;

app-crash)
  pid=$(app_pid); [[ -n "$pid" ]] || err "no app pid"
  now > "$R/app-crash-time.txt"
  kill -9 "$pid"
  wait_pid_exit "$pid" 30 || err "app did not die"
  reopen app-reopen-time.txt
  finish_after after-app
  print -r -- "app crash done"
  ;;

host-kill)
  sig="${1:?KILL or SEGV}"; d="$R/kill-$sig"; /bin/mkdir -p "$d"
  hp=$(host_pid); [[ -n "$hp" ]] || err "no BattyHost to kill"
  # Every descendant of the host (a shell may sit under a shim).
  shells=( $(/bin/ps -A -o pid=,ppid= | /usr/bin/python3 -c '
import sys
h = int(sys.argv[1]); kids = {}
for l in sys.stdin:
    p, pp = map(int, l.split()); kids.setdefault(pp, []).append(p)
out, todo = [], list(kids.get(h, []))
while todo:
    p = todo.pop(); out.append(p); todo += kids.get(p, [])
print(" ".join(map(str, out)))' "$hp") )
  print -r -- "host=$hp" > "$d/before.txt"
  print -r -- "shells=${shells[*]}" >> "$d/before.txt"
  print -r -- "app=$(app_pid)" >> "$d/before.txt"
  /bin/cp "$HOME/Library/Application Support/Batty Beta/terminal-layout.json" "$d/terminal-layout.json" 2>/dev/null
  now > "$d/time.txt"
  kill -"$sig" "$hp"
  t0=$SECONDS
  if wait_ping 10; then print -r -- "ok secs=$(( SECONDS - t0 ))" > "$d/ping.txt"; else print -r -- failed > "$d/ping.txt"; fi
  print -r -- "app=$(app_pid)" >> "$d/ping.txt"
  deadline=$(( SECONDS + 15 ))
  while (( $(pids_alive $shells) > 0 )) && (( SECONDS < deadline )); do sleep 1; done
  /bin/ps -A -o pid=,ppid=,pgid=,stat=,tty=,lstart=,comm= > "$d/ps.txt"
  tmo 20 /usr/sbin/screencapture -x "$d/lost-helper.png" 2>/dev/null
  [[ "$sig" == KILL ]] && /bin/cp "$d/lost-helper.png" "$R/lost-helper.png" 2>/dev/null
  out=$(tmo 30 "$CLI" new "$S/s3" --json) || err "batty new after the host kill failed: $out"
  pane=$(print -r -- "$out" | json_field paneID)
  for k in k1 k2; do
    out=$(tmo 30 "$CLI" tab new --pane "$pane" -c "$S/bin/mark $sig-$k" --json) || err "tab new $sig-$k failed: $out"
    deadline=$(( SECONDS + 30 )); until [[ -s "$S/pids/$sig-$k" ]]; do (( SECONDS < deadline )) || break; sleep 1; done
  done
  /bin/ps -A -o pid=,ppid=,pgid=,stat=,tty=,lstart=,comm= > "$d/ps-fresh.txt"
  print -r -- "host=$(host_pid)" > "$d/fresh.txt"
  for k in k1 k2; do print -r -- "$k=$(<"$S/pids/$sig-$k" 2>/dev/null)" >> "$d/fresh.txt"; done
  if [[ "$sig" == SEGV ]]; then
    deadline=$(( SECONDS + 60 ))
    until /bin/ls ~/Library/Logs/DiagnosticReports/BattyHost*.ips >/dev/null 2>&1; do (( SECONDS < deadline )) || break; sleep 2; done
  fi
  print -r -- "host-kill $sig done"
  ;;

stale-host)
  # Keep terminals running: the quit leaves the layout to restore.
  /usr/bin/defaults write "$BUNDLE_ID" co.sstools.Batty.confirmQuit -bool NO
  app_quit 120 || err "quit A before the stale host"
  /usr/bin/defaults delete "$BUNDLE_ID" co.sstools.Batty.confirmQuit 2>/dev/null
  src=( "$APP"/Contents/Library/LaunchAgents/*.host.plist(N) )
  (( ${#src} )) || err "no embedded host plist"
  label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$src[1]")
  services=$(/usr/bin/plutil -extract MachServices xml1 -o - "$src[1]" | /usr/bin/sed -n '/<dict>/,/<\/dict>/p')
  stale="$S/stale/BattyHost"
  /bin/mkdir -p "${stale:h}"
  /bin/cp "$APP/Contents/Resources/bin/BattyHost" "$stale" || err "copy BattyHost"
  tmo 60 /usr/bin/codesign --force -s - "$stale" || err "ad-hoc codesign of the copy"
  tmo 30 /usr/bin/codesign -dvvv "$stale" > "$R/stale-codesign.txt" 2>&1
  now > "$R/stale-time.txt"
  # write_agent boots out the real host job first; its shells end with it.
  write_agent "$label" "$AGENT_DIR/$label-stale.plist" \
    "<key>MachServices</key>$services<key>ProcessType</key><string>Interactive</string><key>AbandonProcessGroup</key><true/>" \
    "$stale" || err "stale host bootstrap failed"
  tmo 20 /bin/launchctl kickstart "gui/$uid/$label" </dev/null || err "kickstart of the stale host failed"
  deadline=$(( SECONDS + 30 ))
  until sp=$(/usr/bin/pgrep -f "^$stale" | /usr/bin/head -1) && [[ -n "$sp" ]]; do
    (( SECONDS < deadline )) || err "the stale host did not start"
    sleep 1
  done
  print -r -- "pid=$sp
path=$stale" > "$R/stale-host.txt"
  off=$(stream_size)
  reopen stale-reopen-time.txt
  wait_log $off 90 "terminal helper replaced|terminal helper connection: " >/dev/null \
    || print -r -- "WARNING: no replacement or connection outcome within 90s"
  wait_log $off 60 "restore: " >/dev/null || print -r -- "WARNING: no restore line within 60s"
  sleep 5
  /bin/zsh "$SELF" snapshot after || err "snapshot after failed"
  print -r -- "stale host done"
  ;;

collect)
  L="$R/logs"
  /usr/bin/grep -E 'restore:' "$STREAM" > "$L/restore.log" 2>/dev/null
  /usr/bin/grep -E 'sparkle-auto:' "$STREAM" > "$L/sparkle-auto.log" 2>/dev/null
  /usr/bin/grep -E 'BattyHost' "$STREAM" > "$L/battyhost.log" 2>/dev/null
  /usr/bin/grep -E 'org.sparkle-project|Autoupdate' "$STREAM" > "$L/sparkle.log" 2>/dev/null
  tmo 120 /usr/bin/log show --last 60m --info --style compact \
    --predicate 'eventMessage CONTAINS "-67065" OR eventMessage CONTAINS "terminal helper connection" OR eventMessage CONTAINS "helper unavailable"' \
    > "$L/security.log" 2>&1
  /bin/cp ~/Library/Logs/DiagnosticReports/Batty*.ips "$R/crashes/" 2>/dev/null
  tmo 20 /usr/bin/defaults read "$BUNDLE_ID" > "$R/defaults.txt" 2>&1
  now > "$R/collected.txt"
  print -r -- "collected"
  ;;

*)
  print -r -- "GUEST-ERROR: unknown step '$step'"; exit 2 ;;
esac
exit 0
