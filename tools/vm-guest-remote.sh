#!/bin/zsh
# vm-guest-remote.sh — runs INSIDE the Tart guest only (called by
# tools/run-remote-loop-vm.sh through `tart exec`). One step per call (#1251):
#
#   setup resolve     extract the sources and resolve the packages
#   setup build       the UI runner's build-for-testing
#   setup broker      bootstrap the built app's broker (vm-guest-broker.sh)
#   launch            open Batty Beta with the stand-in Paired Server
#   scenario <name>   run one scenario's `batty` calls and save their output
#   collect           crash reports, app log, defaults
#
# This script only records; tools/remote-loop-check.py judges on the host.
# Each `batty` call writes <name>.json (stdout), <name>.err and <name>.rc into
# ~/results/<scenario>/. Every wait polls JSON up to a bound. Exit 0 when the
# step ran to its end, whatever the app answered; any other exit prints one
# `GUEST-ERROR: <detail>` line, which the host turns into its ERROR.

set -u

[[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" == "1" ]] || { print -r -- "GUEST-ERROR: refusing: not a VM guest"; exit 1; }

SHARE="/Volumes/My Shared Files/run"
SRC="$HOME/src"
DD="$SRC/DerivedData"
APP="$DD/Build/Products/Debug/Batty Beta.app"
CLI="$APP/Contents/Resources/bin/batty"
TOOLS="$HOME/remote-loop/tools"
R="$HOME/results"
BUNDLE_ID="co.sstools.Batty.beta"
OPT_IN_KEY="co.sstools.Batty.remoteTerminalsEnabled"
AGENT_CONTROL_KEY="co.sstools.Batty.remoteAgentControl"
KEEP_KEY="co.sstools.Batty.keepTerminalsRunningWhenBattyQuits"

tmo() { local s=$1; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' -- "$s" "$@"; }
app_pid() { /usr/bin/pgrep -x "Batty Beta" | /usr/bin/head -1; }
shot() { tmo 20 /usr/sbin/screencapture -x "$D/screen.png" >/dev/null 2>&1; return 0; }
err() {
  print -r -- "GUEST-ERROR: $*"
  [[ -n "${D:-}" ]] && shot
  exit 3
}

# record <name> <batty args...>: one call, its output saved. A refusal is an
# answer, not an error; only a call that never returns stops the step.
record() {
  local name=$1 rc; shift
  tmo 45 "$CLI" "$@" > "$D/$name.json" 2> "$D/$name.err" < /dev/null
  rc=$?
  print -r -- "$rc" > "$D/$name.rc"
  (( rc != 142 )) || err "timeout: batty ${*[1,2]} gave no answer in 45 s ($name)"
  return 0
}

# test_json <name> <expression>: whether the Python expression over the saved
# document `d` is true. `t(id)` is that terminal in a `remote list` reply,
# `tabs()` the Tabs in a `list` reply, `want` the variable WANT: a value the app
# gave goes in there, never into the expression.
test_json() {
  /usr/bin/python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    t = lambda i: next((x for x in d.get("terminals", []) if x.get("id") == i), {})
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

# open_app <YES|NO>: the stand-in gateway, with the opt-in set for this launch.
open_app() {
  local deadline=$(( SECONDS + 60 ))
  tmo 30 /usr/bin/open --env BATTY_UI_TEST_MODE=1 --env BATTY_UI_TEST_FAKE_GATEWAY=mixed -a "$APP" \
    --args -ApplePersistenceIgnoreState YES "-$KEEP_KEY" NO "-$OPT_IN_KEY" "$1" || err "open failed"
  until tmo 10 "$CLI" ping >/dev/null 2>&1; do
    (( SECONDS < deadline )) || err "timeout: batty ping answers after launch"
    sleep 1
  done
  wait_json 30 "the app lists its first Tab" first-tab 'tabs()' list --json
}

quit_app() {
  local pid=$(app_pid) deadline=$(( SECONDS + 30 ))
  [[ -n "$pid" ]] || return 0
  tmo 30 /usr/bin/osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null || err "quit failed"
  while kill -0 "$pid" 2>/dev/null; do
    (( SECONDS < deadline )) || err "timeout: the app exits after quit"
    sleep 1
  done
}

DISCONNECTED=uitest-disconnected
ELSEWHERE=uitest-controlled-elsewhere

allow_agents() { /usr/bin/defaults write "$BUNDLE_ID" "$AGENT_CONTROL_KEY" -bool YES || err "defaults write"; }

# attach_when_allowed <name> <args...>: the running app sees the setting a
# moment after it is written; a refusal changes nothing, so asking again is safe.
attach_when_allowed() {
  local name=$1; shift
  wait_json 20 "the setting that lets agents attach is on" "$name" 'd.get("error", {}).get("kind") != "agent-control-off"' remote attach "$@" --json
}

wait_controlled() { wait_json 20 "$DISCONNECTED has a controller" "$1" "t('$DISCONNECTED').get('controlled') is True" remote list --json; }

# The stand-in's first bytes set this title, so it shows that the stream reached the Tab.
wait_shown() {
  local WANT=$1
  wait_json 20 "the attached Tab shows the terminal" after "any(x['id'] == want and x['title'] == 'uitest-remote-ready' for x in tabs())" list --json
}

scenario() {
  local tab
  case "$1" in
  servers)
    record servers remote servers --json ;;
  list)
    record list remote list --json
    # The stand-in ends uitest-ended after its first listing.
    wait_json 20 "uitest-ended has ended" ended "t('uitest-ended').get('state') == 'exited'" remote list --json
    record disconnected remote list --disconnected --json ;;
  refused)
    /usr/bin/defaults delete "$BUNDLE_ID" "$AGENT_CONTROL_KEY" 2>/dev/null
    record before list --json
    record attach remote attach "$DISCONNECTED" --json
    record after list --json
    record remote remote list --json ;;
  attach)
    allow_agents
    attach_when_allowed attach "$DISCONNECTED"
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    wait_controlled remote
    wait_shown "$tab" ;;
  observe)
    record attach remote attach "$ELSEWHERE" --observe --json
    tab=$(field attach tabID)
    [[ -n "$tab" ]] || return 0
    wait_shown "$tab"
    record remote remote list --json ;;
  detach)
    # Alone, or with the Tab that `attach` left open.
    allow_agents
    record open remote list --json
    test_json open "t('$DISCONNECTED').get('openTabID')" || attach_when_allowed attach "$DISCONNECTED"
    wait_controlled open
    tab=$(/usr/bin/python3 -I -c 'import json,sys
print(next((x.get("openTabID") or "" for x in json.load(open(sys.argv[1]))["terminals"] if x["id"] == sys.argv[2]), ""))' "$D/open.json" "$DISCONNECTED")
    [[ -n "$tab" ]] || return 0
    record close tab close --tab "$tab" --json
    wait_json 20 "$DISCONNECTED has no controller after its Tab closed" closed "t('$DISCONNECTED').get('controlled') is False" remote list --json
    record closed-tabs list --json
    record last remote attach --last --json
    tab=$(field last tabID)
    [[ -n "$tab" ]] || return 0
    wait_controlled remote
    wait_shown "$tab" ;;
  off)
    quit_app
    open_app NO
    record servers remote servers --json
    record list remote list --json
    record attach remote attach "$DISCONNECTED" --observe --json ;;
  *) print -r -- "GUEST-ERROR: unknown scenario '$1'"; exit 2 ;;
  esac
}

step="${1:-}"; shift || true
case "$step" in
setup)
  what="${1:-}"
  /bin/mkdir -p "$R/setup" "$SRC/Batty" "$SRC/SlidingTabs" "$TOOLS"
  cd "$SRC/Batty" || err "cd"
  signing=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
    BATTY_ENTITLEMENTS=Batty/Batty-local.entitlements PROVISIONING_PROFILE_SPECIFIER=)
  case "$what" in
  resolve)
    : > "$R/setup/started"
    /bin/cp "$SHARE"/tools/*.sh "$TOOLS/" || err "copy tools"
    /usr/bin/tar -xf "$SHARE/batty.tar" -C "$SRC/Batty" || err "extract Batty"
    /usr/bin/tar -xf "$SHARE/slidingtabs.tar" -C "$SRC/SlidingTabs" || err "extract SlidingTabs"
    print -r -- '#include "Beta.xcconfig"' > Configuration/Active.xcconfig
    # A fresh clone's first resolution sometimes fails (exit 74): one retry.
    for attempt in 1 2; do
      tmo 140 xcodebuild -workspace Batty.xcworkspace -scheme 'Batty UI Tests' -resolvePackageDependencies >> "$R/setup/resolve.log" 2>&1 && exit 0
    done
    err "package resolution failed twice (setup/resolve.log)" ;;
  build)
    tmo 960 xcodebuild -workspace Batty.xcworkspace -scheme 'Batty UI Tests' -destination 'platform=macOS' \
      -derivedDataPath "$DD" "${signing[@]}" build-for-testing > "$R/setup/build.log" 2>&1
    rc=$?
    (( rc == 0 )) || { /usr/bin/grep -E ' error: |BUILD FAILED' "$R/setup/build.log" | /usr/bin/head -5; err "the build failed, exit $rc (setup/build.log)"; }
    [[ -x "$CLI" ]] || err "the build made no batty CLI" ;;
  broker)
    tmo 90 /bin/zsh "$TOOLS/vm-guest-broker.sh" "$APP" "$R/setup/broker-diagnostics.log" < /dev/null || err "broker bootstrap (setup/broker-diagnostics.log)" ;;
  *) print -r -- "GUEST-ERROR: unknown setup step '$what'"; exit 2 ;;
  esac
  ;;

launch)
  D="$R/launch"; /bin/mkdir -p "$D"
  /usr/bin/defaults delete "$BUNDLE_ID" "$AGENT_CONTROL_KEY" 2>/dev/null
  open_app YES
  print -r -- "{\"pid\": \"$(app_pid)\"}" > "$D/app.json"
  ;;

scenario)
  name="${1:?name}"
  D="$R/$name"; /bin/mkdir -p "$D"
  before=$(app_pid)
  scenario "$name"
  shot
  print -r -- "{\"pidBefore\": \"$before\", \"pidAfter\": \"$(app_pid)\", \"seconds\": $SECONDS, \"done\": true}" > "$D/meta.json"
  ;;

collect)
  D=""; C="$R/collect"; /bin/mkdir -p "$C/crashes"
  [[ -f "$R/setup/started" ]] || err "nothing says when the run started"
  # The list comes from what was found, so a report that can't be copied counts too.
  /usr/bin/find ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports -name '[Bb]atty*.ips' -newer "$R/setup/started" \
    -exec /usr/bin/basename {} \; -exec /bin/cp {} "$C/crashes/" \; > "$C/crashes.txt" 2> "$C/crashes.err"
  tmo 90 /usr/bin/log show --last 30m --info --style compact --predicate 'subsystem BEGINSWITH "co.sstools.Batty"' > "$C/app.log" 2>&1
  tmo 20 /usr/bin/defaults read "$BUNDLE_ID" > "$C/defaults.txt" 2>&1
  print -r -- '{"done": true}' > "$C/meta.json"
  ;;

*)
  print -r -- "GUEST-ERROR: unknown step '$step'"; exit 2 ;;
esac
exit 0
