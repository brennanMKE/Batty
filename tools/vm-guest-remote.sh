#!/bin/zsh
# vm-guest-remote.sh — runs INSIDE the Tart guest only (called by
# tools/run-remote-loop-vm.sh through `tart exec`). One step per call (#1251):
#
#   setup resolve     extract the sources and resolve the packages
#   setup build       the UI runner's build-for-testing
#   setup broker      bootstrap the built app's broker (vm-guest-broker.sh)
#   prompts first     before all that, and only for the `prompts-…` scenarios (#1354): their
#                     tools, and a screen without macOS's own question
#   prompts sip       turn SIP on; the host then restarts the guest
#   prompts again     after the restart
#   launch            open Batty Beta with the stand-in Paired Server
#   server            start a throwaway Belfry server, pair with it, and open
#                     Batty Beta with BattyGateway and BattyHost
#   recover <name>    after that scenario stopped: a new server and the app open
#   scenario <name>   run one scenario's `batty` calls and save their output
#   collect           crash reports, logs, defaults
#
# This script only records; tools/remote-loop-check.py judges on the host.
# Each `batty` call writes <name>.json (stdout), <name>.err and <name>.rc into
# ~/results/<scenario>/. Every wait polls JSON up to a bound. Exit 0 when the
# step ran to its end, whatever the app answered; any other exit prints one
# `GUEST-ERROR: <detail>` line, which the host turns into its ERROR.

set -u
zmodload zsh/datetime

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

HELPER="$TOOLS/remote-loop-helper.py"
BELFRY="$HOME/remote-loop/belfry/belfry-beta"
AGENT_DIR="$HOME/Library/Application Support/BattyUITests/agents"
# What the scenarios with a real server share. Never copied to the results: the
# server's ready line has the pairing code, and the client folder a key.
STATE="$HOME/remote-loop/state"
STREAM="$R/server/stream.log"
OPENED="$HOME/remote-loop/tabs"
RELAY_PORT=47912
uid="$(/usr/bin/id -u)"
source "${0:A:h}/remote-loop-scenarios.zsh"
source "${0:A:h}/remote-loop-prompt-scenarios.zsh"

app_pid() { /usr/bin/pgrep -x "Batty Beta" | /usr/bin/head -1; }
shot() { tmo 20 /usr/sbin/screencapture -x "$D/screen.png" >/dev/null 2>&1; return 0; }
WATCH_APP=1
app_sample() { tmo 40 /usr/bin/sample "$(app_pid)" 3 -file "$D/$1.txt" >/dev/null 2>&1; return 0; }
app_said() { tmo 60 /usr/bin/log show --last 1m --info --debug --style compact --predicate "processID == $(app_pid)" > "$D/app-system.log" 2>/dev/null; return 0; }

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
  prompts-*) prompt_scenario "$1" ;;
  *) real_scenario "$1" ;;
  esac
}

# --- A real Belfry server: what remote-loop-scenarios.zsh asks for ---

agent_gone() { ! tmo 20 /bin/launchctl print "gui/$uid/$1" >/dev/null 2>&1 < /dev/null; }
stop_agent() {  # stop_agent <label>: ends it and waits until launchd has let it go
  local deadline=$(( SECONDS + 20 ))
  tmo 20 /bin/launchctl bootout "gui/$uid/$1" </dev/null >/dev/null 2>&1
  until agent_gone "$1"; do (( SECONDS < deadline )) || err "timeout: launchd lets go of $1"; sleep 0.2; done
}
start_agent() {  # start_agent <label> <extra xml> <program> <args...>
  local label=$1 extra=$2 args="" a plist="$AGENT_DIR/$1.plist"; shift 2
  for a in "$@"; do args+="<string>${a//&/&amp;}</string>"; done
  /bin/mkdir -p "$AGENT_DIR"
  print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>$args</array>
<key>ProcessType</key><string>Interactive</string>
$extra
</dict></plist>" > "$plist"
  stop_agent "$label"
  tmo 20 /bin/launchctl bootstrap "gui/$uid" "$plist" </dev/null || err "launchd refused $label"
}

L=co.sstools.remote-loop
relay_down() { stop_agent $L.relay; /bin/rm -f "$STATE/relay-ready"; }
relay_up() {
  start_agent $L.relay "<key>RunAtLoad</key><true/>" /usr/bin/python3 -I "$HELPER" relay $RELAY_PORT "$(state port)" "$STATE/relay-ready"
  wait_for 20 "the relay listens" test -s "$STATE/relay-ready"
}

batty_agent() {  # batty_agent <host|gateway> <extra xml>: the embedded agent with an absolute path
  local src=( "$APP"/Contents/Library/LaunchAgents/*.$1.plist(N) ) label services
  (( ${#src} )) || err "no embedded $1 plist"
  label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$src[1]")
  services=$(/usr/bin/plutil -extract MachServices xml1 -o - "$src[1]" | /usr/bin/sed -n '/<dict>/,/<\/dict>/p')
  start_agent "$label" "<key>MachServices</key>$services$2" "$APP/Contents/Resources/bin/Batty${(C)1}"
}

server_stop() { stop_agent $L.server; }
server_start() {  # server_start <test-server arguments...>
  start_agent $L.server "<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>$STATE/ready.json</string><key>StandardErrorPath</key><string>$STATE/server.err</string>" \
    "$BELFRY" test-server "$@"
}
server_allowed() { :; }
opening() { :; }
opened() { print -r -- "$1" >> "$OPENED"; }
helpers_start() {
  batty_agent host "<key>AbandonProcessGroup</key><true/>"
  gateway_start
}
gateway_start() {
  batty_agent gateway "<key>EnvironmentVariables</key><dict><key>BELFRY_CLIENT_HOME</key><string>$STATE/client</string></dict>"
}

# As a user opens it: no test mode, no stand-in, Keep terminals running at its default.
open_real() {
  /usr/bin/defaults delete "$BUNDLE_ID" "$KEEP_KEY" 2>/dev/null
  /usr/bin/defaults write "$BUNDLE_ID" "$OPT_IN_KEY" -bool YES || err "defaults write"
  tmo 30 /usr/bin/open -a "$APP" || err "open failed"
  wait_for 60 "batty ping answers after launch" tmo 10 "$CLI" ping
  wait_json 30 "the app lists its first Tab" first-tab 'tabs()' list --json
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
    /bin/cp "$SHARE"/tools/* "$TOOLS/" || err "copy tools"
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

prompts)
  /bin/mkdir -p "$R/setup"
  prompts_setup "${1:?first, sip or again}"
  ;;

launch)
  D="$R/launch"; /bin/mkdir -p "$D"
  /usr/bin/defaults delete "$BUNDLE_ID" "$AGENT_CONTROL_KEY" 2>/dev/null
  open_app YES
  print -r -- "{\"pid\": \"$(app_pid)\"}" > "$D/app.json"
  ;;

server)
  D="$R/server"; /bin/mkdir -p "$D"
  [[ -x "$HOME/remote-loop/belfry/belfry-beta" ]] || /bin/cp -R "$SHARE/belfry" "$HOME/remote-loop/" || err "copy belfry-beta"
  start_agent $L.log "<key>RunAtLoad</key><true/><key>StandardOutPath</key><string>$STREAM</string>" \
    /usr/bin/log stream --level info --style compact --predicate 'subsystem BEGINSWITH "co.sstools.Batty"'
  wait_for 30 "the log is recorded" test -s "$STREAM"
  [[ ! -d "$LAB" ]] || prompts_switch YES
  real_server loop
  print -r -- "{\"pid\": \"$(app_pid)\"}" > "$D/app.json"
  ;;

recover)
  [[ ! -d "$LAB" ]] || prompts_switch YES
  recover "${1:?name}"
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
  /usr/bin/find ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports \( -name '[Bb]atty*.ips' -o -name 'belfry*.ips' \) -newer "$R/setup/started" \
    -exec /usr/bin/basename {} \; -exec /bin/cp {} "$C/crashes/" \; > "$C/crashes.txt" 2> "$C/crashes.err"
  tmo 90 /usr/bin/log show --last 30m --info --style compact --predicate 'subsystem BEGINSWITH "co.sstools.Batty"' > "$C/app.log" 2>&1
  # Belfry prints no code there; its ready line, which has one, stays in the guest.
  [[ -f "$STATE/server.err" ]] && /bin/cp "$STATE/server.err" "$C/belfry-server.err"
  tmo 90 /usr/bin/log show --last 30m --info --style compact --predicate 'subsystem BEGINSWITH "co.sstools.Belfry"' > "$C/belfry.log" 2>&1
  tmo 20 /usr/bin/defaults read "$BUNDLE_ID" > "$C/defaults.txt" 2>&1
  print -r -- '{"done": true}' > "$C/meta.json"
  ;;

*)
  print -r -- "GUEST-ERROR: unknown step '$step'"; exit 2 ;;
esac
exit 0
