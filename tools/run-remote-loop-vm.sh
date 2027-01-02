#!/bin/zsh
# run-remote-loop-vm.sh — the automated remote terminal loop (#1251): build
# Batty Beta in a disposable Tart VM, drive its `batty remote` verbs there and
# end in one result.json and one CHECK REMOTE line, with nobody asked.
#
# The first group of scenarios runs against the stand-in Paired Server inside the
# app (#0952), the second against a throwaway Belfry server that the guest starts
# and pairs with. This Mac only builds that server; nothing here runs the app, the
# CLI or `belfry` on it.
#
# Per run:
#   1. Resolve --ref; with --if-needed, stop at once when nothing listed in
#      tools/remote-loop-paths.txt changed since the last green run.
#   2. Take the loop's lock, sweep stale clones, wait for a free slot, disk,
#      memory, lease (tools/vm-lib.zsh, shared with the UI and Sparkle runners).
#      Before that, build Belfry, or take the build kept for its commit
#      (tools/remote-loop-belfry.sh).
#   3. Export the commit and SlidingTabs as tar files; clone and boot.
#   4. In the guest, tools/vm-guest-remote.sh: build, broker, then for each group
#      its launch and its scenarios, collect. Every step has its own bound, and
#      the clone one for all of them; a scenario that stops doesn't stop the ones
#      after it.
#   5. Stop and delete the clone, then tools/remote-loop-check.py judges the
#      saved JSON. Last line on every path: CHECK REMOTE: PASSED|FAILED|ERROR
#      (detail). Exit 0 passed, 1 a check failed, 2 could not run, 129/130/143
#      interrupted.
#
# Usage:
#   tools/run-remote-loop-vm.sh [--scenario <list>] [--ref <commit-ish>] \
#       [--belfry <commit-ish>] [--prompt-tools <folder>] [--if-needed] [--dry-run] \
#       [--expect <check-id>=<json>]...
#
#   tools/run-remote-loop-vm.sh                       # all scenarios, HEAD
#   tools/run-remote-loop-vm.sh --if-needed           # after a merge
#   tools/run-remote-loop-vm.sh --scenario detach     # one, alone
#   tools/run-remote-loop-vm.sh --scenario servers --expect servers/count=2
#                                                     # prove that it can fail
#
# Scenarios: servers, list, refused, attach, observe, detach, off (stand-in);
# create, drop, half-open, half-open-path, relaunch, relaunch-quick, requests, changes,
# no-client, close-keeps, child-request, show, terminal-show-front, split, split-wait, tab-new, view, focus, dev-servers, session-new, closes, bells, unshown, unshown-elsewhere,
# unshown-many, child, modes-late, control-named, needs-you, needs-you-alone, ended,
# server-back, project-..., server-restart, project-server-restart (only with a Belfry that
# can restart its test server: 0.4.4 or later), server-gone, view-only (real server,
# --belfry, default its main). They always run in that order. Nothing is clicked. Commit first:
# `git archive` of the ref is what is tested.
#
# Real macOS permission prompts in the Bell Feed (#1354), only when named and never
# with others: prompts-app, prompts-terminal, prompts-two, prompts-restart, prompts-off,
# prompts-lock, prompts-switch, or `prompts` for all of them. They need
# --prompt-tools <folder> from tools/remote-loop-prompts.sh, and the guest restarts once
# with SIP on.
#   tools/run-remote-loop-vm.sh --scenario prompts --belfry <commit-ish> --prompt-tools <folder>
#
# Results: build/remote-loop/<run-id>/ (result.json, summary.txt, one folder
# per scenario). See docs/ui-testing-vm.md, "Remote loop runner (#1251)".

set -euo pipefail

CHECK_LINE=""
RESULTS_DIR=""
# Runs EXIT_HANDLER on every way out, also when a signal comes while a function runs.
source "${0:A:h}/exit-lib.zsh"
finish_check_line() {
  local rc=$1
  if [[ -z "$CHECK_LINE" ]] && (( rc != 0 )); then
    if (( INTERRUPTED )); then
      CHECK_LINE="CHECK REMOTE: ERROR (interrupted)"
    else
      CHECK_LINE="CHECK REMOTE: ERROR (aborted, exit $rc)"
      rc=2
    fi
  fi
  # result.json exists after every run that got a results folder.
  if [[ -n "$RESULTS_DIR" && -d "$RESULTS_DIR" && ! -s "$RESULTS_DIR/result.json" ]]; then
    judge --error "${${CHECK_LINE#CHECK REMOTE: ERROR \(}%\)}" >/dev/null 2>&1
  fi
  if [[ -n "$CHECK_LINE" ]]; then
    [[ -n "$RESULTS_DIR" && -d "$RESULTS_DIR" ]] && print -r -- "$CHECK_LINE" >> "$RESULTS_DIR/summary.txt"
    print -r -- "$CHECK_LINE"
  fi
  return $rc
}
# Until cleanup() takes over below, so a usage error still ends with a CHECK line.
EXIT_HANDLER=finish_check_line

log()  { print -r -- "==> $*"; [[ -n "$RESULTS_DIR" && -d "$RESULTS_DIR" ]] && print -r -- "==> $*" >> "$RESULTS_DIR/summary.txt"; return 0; }
fail() { print -r -- "!! $*" >&2; CHECK_LINE="CHECK REMOTE: ERROR ($*)"; exit 2; }

REPO="${0:A:h:h}"
source "$REPO/tools/vm-lib.zsh"

PREFIX="batty-uitest"
GUEST_MEM_MB=12288
# 102 s was seen on a loaded host. A longer bound costs a healthy run nothing.
BOOT_TIMEOUT_SECS=300
BUDGET_SECS=$(( 41 * 60 ))
SLIDINGTABS_REPO="${REPO:h}/SlidingTabs"
LOOP_DIR="$REPO/build/remote-loop"
LAST_GREEN="$LOOP_DIR/last-green.json"
GUEST_TOOL="/bin/zsh '/Volumes/My Shared Files/run/tools/vm-guest-remote.sh'"
STAND_IN=(servers list refused attach observe detach off)
REAL=(create drop half-open half-open-path relaunch relaunch-quick requests changes no-client close-keeps child-request show terminal-show-front split split-wait tab-new view focus dev-servers session-new closes bells unshown unshown-elsewhere unshown-ended unshown-many child modes-late control-named needs-you needs-you-alone ended server-back project-save project-open project-start project-again project-relaunch project-relaunch-elsewhere project-relaunch-closed project-relaunch-ended project-relaunch-away project-ended project-frozen project-dropped project-twice project-elsewhere project-ended-tab project-detach project-arranged project-arranged-both project-arranged-away project-added project-reconnect-held project-end project-end-frozen project-commands server-restart project-server-restart server-gone view-only)
ALL_SCENARIOS=("${STAND_IN[@]}" "${REAL[@]}")
# In this order: the last one leaves the guest's own session, and may not come back.
PROMPTS=(prompts-app prompts-terminal prompts-two prompts-restart prompts-off prompts-lock prompts-switch)
typeset -A SCENARIO_SECS
SCENARIO_SECS=(servers 60 list 60 refused 60 attach 100 observe 60 detach 130 off 160
  create 180 drop 240 half-open 300 half-open-path 300 relaunch 300 relaunch-quick 360 requests 240 changes 240 no-client 240 close-keeps 240 child-request 240 show 300 terminal-show-front 300 split 240 split-wait 240 tab-new 240 view 240 focus 300 dev-servers 300 session-new 240 closes 300 bells 240 unshown 300 unshown-elsewhere 300 unshown-ended 300 unshown-many 420 child 240 modes-late 300 control-named 300 needs-you 240 needs-you-alone 300 ended 240 server-back 360 project-save 240 project-open 300 project-start 180 project-again 240 project-relaunch 300 project-relaunch-elsewhere 360 project-relaunch-closed 300 project-relaunch-ended 300 project-relaunch-away 600 project-ended 240 project-frozen 240 project-dropped 300 project-twice 300 project-elsewhere 300 project-ended-tab 300 project-detach 300 project-arranged 300 project-arranged-both 360 project-arranged-away 660 project-added 540 project-reconnect-held 240 project-end 360 project-end-frozen 300 project-commands 300 server-restart 400 project-server-restart 420 server-gone 300 view-only 300)
SCENARIO_SECS+=(prompts-app 300 prompts-terminal 300 prompts-two 360 prompts-restart 600 prompts-off 480 prompts-lock 360 prompts-switch 420)
COLLECT_SECS=150

REF="HEAD"; BELFRY_REF="main"; PROMPT_TOOLS=""; IF_NEEDED=0; DRY=0; SCENARIO_ARG=""; EXPECTS=()
while (( $# )); do
  case "$1" in
    --scenario) SCENARIO_ARG="${2:?--scenario needs a value}"; shift 2 ;;
    --ref) REF="${2:?--ref needs a value}"; shift 2 ;;
    --belfry) BELFRY_REF="${2:?--belfry needs a value}"; shift 2 ;;
    --prompt-tools) PROMPT_TOOLS="${2:?--prompt-tools needs a folder}"; shift 2 ;;
    --if-needed) IF_NEEDED=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --expect) [[ "${2:-}" == */*=* ]] || fail "--expect needs <scenario>/<check>=<json>"; EXPECTS+=(--expect "$2"); shift 2 ;;
    -h|--help) sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done
asked=( ${(s:,:)SCENARIO_ARG} )
[[ "$SCENARIO_ARG" != prompts ]] || asked=( "${PROMPTS[@]}" )
WITH_PROMPTS=( ${PROMPTS:*asked} )
if (( ${#WITH_PROMPTS} )); then
  (( ${#WITH_PROMPTS} == ${#asked} )) || fail "the prompts scenarios run without others"
  for f in windows.tar commit.txt bin/promptwatch bin/windows bin/prompt-ui bin/vm-screen bin/login-type bin/PromptLab.app; do
    [[ -e "$PROMPT_TOOLS/$f" ]] || fail "--prompt-tools needs a folder from tools/remote-loop-prompts.sh; it has no $f"
  done
  # Seven scenarios, and a second boot.
  BUDGET_SECS=$(( 75 * 60 ))
  REAL=( "${PROMPTS[@]}" ); ALL_SCENARIOS=( "${PROMPTS[@]}" )
fi
for sc in "${asked[@]}"; do
  (( ${ALL_SCENARIOS[(Ie)$sc]} )) || fail "unknown scenario: $sc (known: ${ALL_SCENARIOS[*]})"
done
SCENARIOS=()
for sc in "${ALL_SCENARIOS[@]}"; do
  (( ${#asked} == 0 || ${asked[(Ie)$sc]} )) && SCENARIOS+=("$sc")
done

STEPS=("setup resolve:300" "setup build:1000" "setup broker:100")
WITH_STAND_IN=( ${SCENARIOS:*STAND_IN} ); WITH_BELFRY=( ${SCENARIOS:*REAL} )
if (( ${#WITH_STAND_IN} )); then
  STEPS+=("launch:120")
  for sc in "${WITH_STAND_IN[@]}"; do STEPS+=("scenario $sc:${SCENARIO_SECS[$sc]}"); done
fi
if (( ${#WITH_BELFRY} )); then
  STEPS+=("server:240")
  for sc in "${WITH_BELFRY[@]}"; do STEPS+=("scenario $sc:${SCENARIO_SECS[$sc]}"); done
fi
STEPS+=("collect:$COLLECT_SECS")

SHA="$(git -C "$REPO" rev-parse --verify --quiet "$REF^{commit}")" || fail "cannot resolve --ref $REF"

# --- Is a run due? ------------------------------------------------------------

if (( IF_NEEDED )); then
  specs=( ${(f)"$(sed -e 's/[[:space:]]*$//' -e '/^#/d' -e '/^$/d' "$REPO/tools/remote-loop-paths.txt")"} )
  (( ${#specs} )) || fail "tools/remote-loop-paths.txt lists nothing"
  green="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["commit"])' "$LAST_GREEN" 2>/dev/null || true)"
  if [[ ! "$green" =~ '^[0-9a-f]{40}$' ]] || ! git -C "$REPO" cat-file -e "$green^{commit}" 2>/dev/null; then
    log "Due: no green run recorded in $LAST_GREEN"
  else
    changed="$(git -C "$REPO" diff --name-only "$green" "$SHA" -- "${specs[@]}")" || fail "git diff $green $SHA failed"
    if [[ -z "$changed" ]]; then
      CHECK_LINE="CHECK REMOTE: PASSED (not needed)"
      log "Nothing on the remote path changed between ${green[1,10]} (last green) and ${SHA[1,10]}"
      exit 0
    fi
    log "Due: $(print -r -- "$changed" | wc -l | tr -d ' ') listed files changed since ${green[1,10]}, first ${changed%%$'\n'*}"
  fi
fi

log "Plan for ${SHA[1,10]}: ${(j:, :)STEPS}; all steps together at most $(( BUDGET_SECS / 60 ))m"

command -v tart >/dev/null || fail "Tart is not installed"
command -v tart-golden >/dev/null || fail "tart-golden not found"
GOLDEN="$(tart-golden require --xcode 27.0)" || fail "tart-golden require --xcode 27.0 failed"
[[ -d "$SLIDINGTABS_REPO/.git" ]] || fail "SlidingTabs repo not found at $SLIDINGTABS_REPO"

if (( DRY )); then
  for f in run-remote-loop-vm.sh remote-loop-belfry.sh remote-loop-prompts.sh remote-loop-prompt-scenarios.zsh remote-loop-scenarios.zsh vm-guest-remote.sh exit-lib.zsh vm-lib.zsh vm-guest-broker.sh; do zsh -n "$REPO/tools/$f" || fail "zsh -n $f"; done
  python3 -I "$REPO/tools/remote-loop-check-selftest.py" >/dev/null || fail "remote-loop-check selftest"
  log "Preflight: zsh -n and the checker's self-test OK; golden $GOLDEN"
  CHECK_LINE="CHECK REMOTE: ERROR (dry run: nothing tested)"
  exit 2
fi

# --- The run --------------------------------------------------------------------

RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
RESULTS_DIR="$LOOP_DIR/$RUN_ID"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
mkdir -p "$RESULTS_DIR/host"
: > "$RESULTS_DIR/summary.txt"
BELFRY_PIN="$(git -C "$REPO" show "$SHA:BattyKit/Package.resolved" 2>/dev/null | python3 -I -c '
import json, sys
s = next(p["state"] for p in json.load(sys.stdin)["pins"] if p["identity"] == "belfry")
print(" ".join(filter(None, [s.get("version"), s.get("revision")])))' 2>/dev/null || true)"
BELFRY_SHA=""
CLONE=""; SHARE=""; LEASE_ID=""; LOCKED=0
# Per user, not per worktree: every checkout of this repo shares one VM slot.
LOCK="$(getconf DARWIN_USER_TEMP_DIR)batty-remote-loop.lock"

judge() {
  local pin=(); [[ -n "$BELFRY_PIN" ]] && pin=(--belfry-pin "$BELFRY_PIN")
  [[ -n "$BELFRY_SHA" ]] && pin+=(--belfry "$BELFRY_SHA")
  python3 -I "$REPO/tools/remote-loop-check.py" --results "$RESULTS_DIR" --out "$RESULTS_DIR/result.json" \
    --scenarios "${(j:,:)SCENARIOS}" --batty "$SHA" --started-at "$STARTED_AT" --seconds "$SECONDS" "${pin[@]}" "${EXPECTS[@]}" "$@"
}

# Safe to call twice: cleanup() calls it again after an interrupt.
stop_vm() {
  if [[ -n "${TEST_PID:-}" ]]; then vm_bounded_kill "$TEST_PID" "step"; unset TEST_PID; fi
  [[ -n "$CLONE" ]] && tart stop "$CLONE" --timeout 30 >/dev/null 2>&1
  if [[ -n "${TART_RUN_PID:-}" ]]; then vm_bounded_kill "$TART_RUN_PID" "tart-run"; unset TART_RUN_PID; fi
  if [[ -n "$CLONE" ]]; then
    tart delete "$CLONE" >/dev/null 2>&1
    tart list | awk '{ print $2 }' | grep -qx "$CLONE" && log "WARNING: could not delete $CLONE; the next run sweeps it"
    CLONE=""
  fi
  return 0
}

cleanup() {
  local rc=$1
  log "Cleaning up (exit $rc)"
  vm_lease_release
  stop_vm
  vm_memory_release
  [[ -n "$SHARE" ]] && rm -rf "$SHARE"
  (( LOCKED )) && rm -f "$LOCK"
  finish_check_line $rc
}
EXIT_HANDLER=cleanup

shlock -f "$LOCK" -p $$ || fail "another remote loop run holds the lock (pid $(cat "$LOCK" 2>/dev/null))"
LOCKED=1

if (( ${#WITH_BELFRY} )); then
  built="$("$REPO/tools/remote-loop-belfry.sh" "$BELFRY_REF" 2> "$RESULTS_DIR/host/belfry.err")" \
    || fail "Belfry $BELFRY_REF: $(tail -1 "$RESULTS_DIR/host/belfry.err")"
  BELFRY_DIR="${built##*$'\n'}"; BELFRY_SHA="${BELFRY_DIR##*-}"
  log "Belfry ${BELFRY_SHA[1,10]} ($BELFRY_REF); Batty pins ${BELFRY_PIN:-?}"
fi

dirty=""; [[ -z "$(git -C "$REPO" status --porcelain -- tools)" ]] || dirty=" (tools/ has uncommitted changes)"
# The scripts come from this checkout, not from the tested commit. A green run
# with other scripts than that commit's says nothing about them.
own_tools=0
git -C "$REPO" diff --quiet "$SHA" -- tools/run-remote-loop-vm.sh tools/remote-loop-check.py tools/{exit,vm}-lib.zsh \
  tools/remote-loop-belfry.sh tools/remote-loop-holder tools/vm-guest-{remote,broker,cli-relay}.sh tools/remote-loop-{scenarios.zsh,prompt-scenarios.zsh,helper.py} && own_tools=1
{
  print -r -- "ref=$REF"; print -r -- "sha=$SHA"; print -r -- "tools=$(git -C "$REPO" rev-parse HEAD)$dirty"
  print -r -- "slidingtabs=$(git -C "$SLIDINGTABS_REPO" rev-parse HEAD)"
  print -r -- "belfry=$BELFRY_SHA"
  (( ! ${#WITH_PROMPTS} )) || print -r -- "prompt-tools=$(<"$PROMPT_TOOLS/commit.txt")"
  print -r -- "golden=$GOLDEN"; print -r -- "scenarios=${SCENARIOS[*]}"; print -r -- "expect=${EXPECTS[*]}"
} > "$RESULTS_DIR/run.txt"
log "Testing $SHA ($REF), scenarios ${SCENARIOS[*]}"

vm_sweep_stale_clones "$PREFIX" "$GOLDEN" ""
# What the sweep left belongs to a live Batty run, which may not be booted yet
# and so isn't seen as "running" by the wait below.
other_clones() { tart list | awk -v p="^$PREFIX-[0-9]+-[0-9]+-[0-9]+\$" '$2 ~ p { print $2 }'; }
deadline=$(( SECONDS + ${WAIT_FOR_SLOT_SECS:-1200} ))
while [[ -n "$(other_clones)" ]]; do
  (( SECONDS < deadline )) || fail "another Batty VM run is active ($(other_clones | head -1))"
  log "Waiting for another Batty VM run ($(other_clones | head -1))"
  sleep 30
done
vm_wait_for_free_slot || fail "$VM_LIB_ERROR"

free_kb=$(df -k / | awk 'NR == 2 { print $4 }')
(( free_kb / 1024 / 1024 >= 20 )) || fail "Only $((free_kb / 1024 / 1024)) GiB free on / — need at least 20 GiB"
need_bytes=$(( (GUEST_MEM_MB + 4096) * 1024 * 1024 ))
if (( $(vm_memory_available_bytes) < need_bytes )); then
  log "Host memory short — requesting via the memory-signal protocol"
  set +e; vm_memory_request_and_wait "$need_bytes" run-remote-loop-vm-batty run-remote-loop-vm "Batty remote loop VM needs guest RAM plus build headroom"; mem_rc=$?; set -e
  (( mem_rc == 0 )) || fail "Memory request not fulfilled (rc=$mem_rc)"
  (( $(vm_memory_available_bytes) >= need_bytes )) || fail "Observer signaled ready but memory is still short"
fi

SHARE="$(mktemp -d "${TMPDIR:-/tmp}/remote-loop.XXXXXX")"
mkdir -p "$SHARE/tools"
# Tar files, not trees: the read-only share doesn't pass symlinks through.
git -C "$REPO" archive -o "$SHARE/batty.tar" "$SHA"
git -C "$SLIDINGTABS_REPO" archive -o "$SHARE/slidingtabs.tar" HEAD
cp "$REPO"/tools/vm-guest-{remote,broker,cli-relay}.sh "$REPO"/tools/remote-loop-{scenarios.zsh,prompt-scenarios.zsh,helper.py} "$SHARE/tools/"
(( ${#WITH_BELFRY} )) && cp -R "$BELFRY_DIR" "$SHARE/belfry"
if (( ${#WITH_PROMPTS} )); then
  mkdir "$SHARE/prompts"
  cp -R "$PROMPT_TOOLS/windows.tar" "$PROMPT_TOOLS/bin" "$SHARE/prompts/"
fi

vm_lease_acquire batty || fail "tart-lease gave no slot"
CLONE="$PREFIX-$RUN_ID"
clone_deadline=$(( SECONDS + BUDGET_SECS ))
log "Cloning $GOLDEN → $CLONE"
tart clone "$GOLDEN" "$CLONE"
vm_boot "$CLONE" "$SHARE" "$RESULTS_DIR/host/tart-run.log" "$BOOT_TIMEOUT_SECS" || fail "$VM_LIB_ERROR"

# Copies what the guest has saved so far, so a later hang still leaves it here.
pull() {
  local tarball="$SHARE/pull.tar" saved=$step_rc
  tart exec "$CLONE" /bin/zsh -lc "tar -C ~/results -cf - ." > "$tarball" 2>/dev/null &
  TEST_PID=$!; vm_wait_bounded 90 "result pull"
  (( step_rc == 0 )) || log "Pulling results failed (exit $step_rc)"
  # Only the guest's own folders: `host/` and the runner's files stay the host's.
  tar -x -C "$RESULTS_DIR" -f "$tarball" ./setup ./launch ./server ./collect ./${^ALL_SCENARIOS} 2>/dev/null
  find "$RESULTS_DIR" -type l -delete
  rm -f "$tarball"
  step_rc=$saved
}

# guest_step <seconds> <step>: runs it and sets `detail`, empty when it went well.
guest_step() {
  local secs=$1 cmd=$2 began=$SECONDS out="$RESULTS_DIR/host/step-${2// /-}.out"
  tart exec "$CLONE" /bin/zsh -lc "$GUEST_TOOL $cmd" > "$out" 2>&1 &
  TEST_PID=$!; vm_wait_bounded "$secs" "$cmd"
  detail=""
  if (( step_rc != 0 )); then
    detail="$(grep '^GUEST-ERROR: ' "$out" | tail -1 | cut -c 14-300)"
    (( step_rc == 124 )) && detail="timeout: $cmd took more than ${secs}s"
    [[ -n "$detail" ]] || detail="$cmd: exit $step_rc"
  fi
  log "guest: $cmd — $(( SECONDS - began )) s${detail:+, stopped: ${(qqqq)detail}}"
  pull
}

# boot_again: shuts the guest down and boots the same clone, for SIP. Sets `detail`.
boot_again() {
  local deadline=$(( SECONDS + 120 ))
  detail=""
  log "Restarting $CLONE with SIP on"
  # The connection may drop before the command reports success.
  tart exec "$CLONE" sudo -n /sbin/shutdown -h now > "$RESULTS_DIR/host/shutdown.out" 2>&1 &
  TEST_PID=$!; vm_wait_bounded 30 "shutdown"
  while kill -0 "$TART_RUN_PID" 2>/dev/null; do
    (( SECONDS < deadline )) || { detail="the guest did not shut down"; return; }
    sleep 1
  done
  wait "$TART_RUN_PID" 2>/dev/null; unset TART_RUN_PID
  # Just after a shutdown macOS can still count the old VM against its limit of two.
  sleep 10
  vm_boot "$CLONE" "$SHARE" "$RESULTS_DIR/host/tart-run-again.log" "$BOOT_TIMEOUT_SECS" || detail="$VM_LIB_ERROR"
}

STEP_ERRORS=(); stopped=""; server_error=""
set +e
if (( ${#WITH_PROMPTS} )); then
  for st in "prompts first:330" "prompts sip:120" restart "prompts again:280"; do
    if [[ "$st" == restart ]]; then boot_again; else guest_step "${st##*:}" "${st%:*}"; fi
    [[ -z "$detail" ]] || { stopped="${st%:*}: $detail"; STEPS=(); break; }
  done
fi
for st in "${STEPS[@]}"; do
  cmd="${st%:*}"; secs="${st##*:}"
  if [[ -n "$server_error" && "$cmd" == scenario\ * ]]; then continue; fi
  # The bounds are for a step that hangs, and add up to more than a clone may
  # live. So the clone's own limit cuts them, with time kept to collect.
  left=$(( clone_deadline - SECONDS ))
  [[ "$cmd" == collect ]] || (( left -= COLLECT_SECS ))
  (( left < secs )) && secs=$left
  if (( secs < 10 )); then
    log "guest: $cmd — not started, the clone's time is up"
    detail="$cmd: not started, the clone's $(( BUDGET_SECS / 60 )) minutes were up"
    case "$cmd" in
      scenario\ *) STEP_ERRORS+=(--step-error "${cmd#scenario }=$detail") ;;
      launch|server|collect) STEP_ERRORS+=(--step-error "$cmd=$detail"); server_error=1 ;;
      *) stopped="$detail"; break ;;
    esac
    continue
  fi
  guest_step "$secs" "$cmd"
  [[ -n "$detail" ]] || continue
  case "$cmd" in
    scenario\ *)
      sc="${cmd#scenario }"
      STEP_ERRORS+=(--step-error "$sc=$detail")
      # Only those with a real server share something that a stop leaves half done.
      if (( ${WITH_BELFRY[(Ie)$sc]} )) && [[ "$sc" != "${WITH_BELFRY[-1]}" ]] && (( clone_deadline - SECONDS > COLLECT_SECS + 240 )); then
        guest_step 240 "recover $sc"
        if [[ -n "$detail" ]]; then
          for rest in "${(@)WITH_BELFRY[${WITH_BELFRY[(Ie)$sc]}+1,-1]}"; do STEP_ERRORS+=(--step-error "$rest=not started: nothing could be set up again after $sc ($detail)"); done
          server_error=1
        fi
      fi ;;
    collect) STEP_ERRORS+=(--step-error "collect=$detail") ;;
    # Everything after it needs the server; what ran before it still counts.
    server) STEP_ERRORS+=(--step-error "server=$detail"); server_error=1 ;;
    *) stopped="$cmd: $detail"; break ;;
  esac
done
if [[ -n "$stopped" && "$stopped" == launch:* ]]; then
  # The app's log and crash reports say why it didn't start.
  tart exec "$CLONE" /bin/zsh -lc "$GUEST_TOOL collect" > "$RESULTS_DIR/host/step-collect.out" 2>&1 &
  TEST_PID=$!; vm_wait_bounded $COLLECT_SECS collect
  pull
fi
stop_vm

if [[ -n "$stopped" ]]; then judged="$(judge --error "$stopped")"; else judged="$(judge "${STEP_ERRORS[@]}")"; fi
rc=$?
set -e
lines=( "${(@f)judged}" )
[[ "${lines[-1]}" == "CHECK REMOTE: "* ]] || fail "remote-loop-check.py gave no verdict (exit $rc)"
(( ${#lines} > 1 )) && for l in "${(@)lines[1,-2]}"; do log "$l"; done
CHECK_LINE="${lines[-1]}"
log "Results: $RESULTS_DIR"

if (( ${#WITH_PROMPTS} )); then
  :  # Says nothing about the other scenarios.
elif (( rc == 0 && ${#SCENARIOS} == ${#ALL_SCENARIOS} )) && ! python3 -I -c 'import json, sys
sys.exit(any(one.get("asked") for one in json.load(open(sys.argv[1]))["notRun"]))' "$RESULTS_DIR/result.json"; then
  log "Not recorded as green: this Belfry couldn't run every scenario"
elif (( rc == 0 && ${#SCENARIOS} == ${#ALL_SCENARIOS} && ! own_tools )); then
  log "Not recorded as green: the loop's scripts here differ from those of ${SHA[1,10]}"
elif (( rc == 0 && ${#SCENARIOS} == ${#ALL_SCENARIOS} )); then
  print -r -- "{\"commit\": \"$SHA\", \"run\": \"$RUN_ID\", \"startedAt\": \"$STARTED_AT\"}" > "$LAST_GREEN"
  log "Recorded ${SHA[1,10]} in $LAST_GREEN"
fi
exit $rc
