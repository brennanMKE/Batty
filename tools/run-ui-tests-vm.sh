#!/bin/zsh
# run-ui-tests-vm.sh — run Batty's UI tests inside a disposable Tart VM.
#
# UI tests never run on this host: XCUITest's testmanagerd bootstraps
# XCTAutomationSupport into every running GUI app it enumerates through
# Accessibility, not just the app under test. On 2026-09-12 a UI test run
# from an unrelated project did exactly that to the user's running Prod
# Batty and crashed it (EXC_BAD_ACCESS in
# -[XCTAutomationSession initWithAccessibilityFramework:dataSource:]),
# killing 38 live Terminal Sessions (#0409). A Batty UI test run on this
# host is the same hazard aimed at the user's own terminals. The
# BattyUITests target refuses to build outside a VM (see the "Refuse to
# build on a host Mac" phase in Batty.xcodeproj), and this script is the
# only supported way to run it. See docs/ui-testing-vm.md.
#
# Per run:
#   1. Preflight: Tart and the golden image present, stale
#      batty-uitest-<run-id> clones swept (before waiting for a slot below --
#      an orphaned clone from a SIGKILLed previous run keeps its `tart run`
#      alive and would otherwise look like "another VM running" forever), no
#      other VM running (Apple allows two macOS guests, and every project on
#      this host shares them and the RAM -- this waits up to
#      WAIT_FOR_SLOT_SECS, default 1200s/20min, polling every
#      WAIT_POLL_SECS, default 30s; WAIT_FOR_SLOT_SECS=0 fails immediately
#      instead), 20 GiB of disk free, enough memory (requested through the
#      memory-signal protocol if the host is short).
#   2. Export a clean snapshot of BOTH repos this build needs, as tar files
#      (never extracted on the host -- this repo commits a real symlink,
#      .cursor/skills/quest, and Tart's virtio-fs share cannot pass a
#      symlink through a read-only mount; extraction happens locally on
#      the guest's own disk instead): `git archive HEAD` of Batty itself,
#      never the live working copy, plus `git archive HEAD` of
#      ../SlidingTabs (BattyKit/Package.swift depends on it via
#      `.package(path: "../../SlidingTabs")`, a separate repo outside this
#      one). The two are laid out as siblings once extracted in the guest,
#      matching the relative path SlidingTabs needs. The tests the filters
#      select are then listed from the Batty archive (tools/ui-test-list.py);
#      a filter that matches none ends the run here, before a VM is booted.
#   3. Clone the golden image, boot headless and muted (`--no-graphics
#      --no-audio`) with the export mounted read-only.
#   4. In the guest: extract both tar files locally, write
#      Configuration/Active.xcconfig to select Beta (it's gitignored, so
#      git archive never carries it, and the scheme's own pre-action only
#      takes effect on the *next* xcodebuild invocation, #0280), then run
#      three bounded guest steps, ad hoc signed (the guest has no
#      certificates): `xcodebuild -workspace Batty.xcworkspace -scheme
#      "Batty UI Tests" build-for-testing`; tools/vm-guest-broker.sh, which
#      starts the built app's embedded broker and a loopback CLI relay
#      (#0419, a fresh guest has never opted in to the broker and the
#      sandboxed UI-test runner cannot run the CLI itself); and
#      `test-without-building` with -only-testing:BattyUITests (or the
#      given specs).
#   5. Stream results back to build/ui-tests/<run-id>/: xcodebuild-build.log
#      and xcodebuild.log (the test step), xcodebuild-stream.log (the host's
#      own copy of the streamed test output), UITests.xcresult,
#      broker-bootstrap.out and broker-diagnostics.log, app-warnings.log,
#      sandbox-denials.log, crashes/, and the host-side tart-run.log
#      (written directly to this results dir, created before boot, so it
#      survives cleanup). Results are also pulled after the build and
#      bootstrap steps, so a later hang or timeout still returns them. The
#      final pull runs in two passes, everything but the result bundle
#      first and then the bundle, each retried once; a failed pull is
#      logged and named next to the CHECK UI line, never silently read past.
#      The run ends with `==> RESULT: ...`, a digest of failing tests from
#      UITests.xcresult (tools/check-report.py --stage ui, Haiku-summarized
#      on failure), the selected tests that didn't finish (compared with
#      expected-tests.txt, the list from step 2), and a final `CHECK UI: ...`
#      line on every exit path. A step ended by its time limit is
#      `RESULT: TEST CUT OFF` and always `CHECK UI: ERROR (cut off by ...)`;
#      exit 0 passed, 1 test or build failure, 2 precondition failure or
#      other abort, 129/130/143 interrupted.
#   6. Cleanup on EXIT (trap): bounded-kill the local `tart exec` test
#      process if still running, `tart stop --timeout 30` the clone (tart's
#      own bound on graceful-then-forceful termination), bounded-kill the
#      backgrounded `tart run` process -- Ctrl-C can't be relied on to stop
#      it (a background job starts with SIGINT ignored), so it is killed
#      explicitly -- release any memory-signal request, `tart delete` the
#      clone, and remove the export. Also runs on
#      INT/TERM/HUP -- zsh does not fire an EXIT trap on an uncaught fatal
#      signal, so each of those is trapped explicitly and turned into
#      `exit <code>`, which does run it. A second INT/TERM/HUP arriving
#      while cleanup itself is running is ignored, not left at the default
#      disposition, so it can't kill the script mid-`tart stop` and skip
#      `tart delete`.
#
# Usage:
#   tools/run-ui-tests-vm.sh                              # all UI tests
#   tools/run-ui-tests-vm.sh BattyUITests/TabRenameTests   # one class
#   tools/run-ui-tests-vm.sh BattyUITests/TabRenameTests/testRenameActiveTabUpdatesChipTitle
#
#   BATTY_UI_KEEP_RECORDINGS=1 tools/run-ui-tests-vm.sh ...   # keep recordings of passing tests (#0448)
#
#   BATTY_UI_DEMO=1 tools/run-ui-tests-vm.sh BattyUITests/DemoSceneTests[/testName]
#       demo mode (#0505): the clone's display is set to 1920x1080 before boot,
#       tools/demo/guest-setup.sh creates the demo repos and installs Node and the
#       agent stand-in in the guest before the build, recordings are kept, and the class's
#       gate (TEST_RUNNER_BATTY_UI_DEMO) is opened. Used by tools/demo/make-demos.sh.
#   BATTY_UI_DEMO_SETUP_ONLY=1 stops after the guest setup step (no build, no tests).
#   BATTY_UI_DEMO_DISPLAY=2400x1600px sets another display size, and
#   BATTY_UI_DEMO_HIDPI=1200x800 gives the guest a 2x desktop of that point size
#       (#1031, tools/demo/guest-hidpi.m; tools/demo/make-hero.sh sets both).
#   BATTY_UI_DEMO_REPOS="owner/repo ..." also clones those GitHub repos (none by default).
#
# Run it in the foreground of a shell: a dropped session costs a clone,
# not a work session.

set -euo pipefail

# ONE shared golden for every project on this host, resolved -- never a literal.
# A hardcoded image name is exactly how seven 68 GB goldens (477 GB) appeared on
# cameron; see Homelab protocols/tart-golden/PROTOCOL.md. `require` asserts the
# Xcode floor and fails in one second, not twenty minutes into a build.
# Exit codes: 0 passed, 1 test or build failure, 2 could not run (a host
# precondition or any other abort; interrupted runs keep 129/130/143). The
# last line printed is always `CHECK UI: PASSED|FAILED|ERROR [(detail)]` (see
# tools/check-report.py); finish_check_line enforces it on every exit path.
CHECK_LINE=""
INTERRUPTED=0
# A non-zero exit that set no CHECK_LINE (a `set -e` abort in git archive,
# tart-lease, tart clone, ...) could not run the tests: report it as ERROR and
# exit 2. Interrupts keep their 129/130/143 status; they are told apart by
# INTERRUPTED, not the status, because git exits 129 on a usage error.
finish_check_line() {
  local rc=$1
  if [[ -z "$CHECK_LINE" ]] && (( rc != 0 )); then
    if (( INTERRUPTED )); then
      CHECK_LINE="CHECK UI: ERROR (interrupted)"
    else
      CHECK_LINE="CHECK UI: ERROR (aborted, exit $rc)"
      rc=2
    fi
  fi
  [[ -n "$CHECK_LINE" ]] && print -r -- "$CHECK_LINE"
  return $rc
}
# Until cleanup() takes over below.
early_exit() {
  local rc=$?
  set +e
  trap - EXIT
  finish_check_line $rc
  exit $?
}
trap early_exit EXIT
trap 'INTERRUPTED=1; exit 129' HUP
trap 'INTERRUPTED=1; exit 130' INT
trap 'INTERRUPTED=1; exit 143' TERM
command -v tart-golden >/dev/null 2>&1 || {
  echo "tart-golden not found on PATH (MacRoot Root/bin) -- see Homelab protocols/tart-golden/PROTOCOL.md" >&2
  CHECK_LINE="CHECK UI: ERROR (tart-golden not found)"
  exit 2
}
GOLDEN="$(tart-golden require --xcode 27.0)" || {
  CHECK_LINE="CHECK UI: ERROR (tart-golden require --xcode 27.0 failed)"
  exit 2
}
PREFIX="batty-uitest"
REPO="${0:A:h:h}"
SLIDINGTABS_REPO="${REPO:h}/SlidingTabs"
GUEST_USER="admin"
GUEST_ROOT="/Users/$GUEST_USER/src"
GUEST_BATTY="$GUEST_ROOT/Batty"
GUEST_RESULTS="/Users/$GUEST_USER/results"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
CLONE="$PREFIX-$RUN_ID"
EXPORT="$(mktemp -d "${TMPDIR:-/tmp}/$PREFIX-export.XXXXXX")"
RESULTS_DIR="$REPO/build/ui-tests/$RUN_ID"
BOOT_TIMEOUT_SECS=120
# Keep in sync with the golden image's memory (`tart set --memory`).
GUEST_MEM_MB=12288

# Demo mode (#0505). Everything below is inert unless BATTY_UI_DEMO=1.
DEMO=0
DEMO_DISPLAY="${BATTY_UI_DEMO_DISPLAY:-1920x1080}"
BUILD_GUEST_SECS=1200
BUILD_HOST_SECS=1500
TEST_GUEST_SECS=2400
TEST_HOST_SECS=2700
if [[ "${BATTY_UI_DEMO:-}" == "1" ]]; then
  DEMO=1
  export BATTY_UI_KEEP_RECORDINGS=1
  TEST_GUEST_SECS=4500
  TEST_HOST_SECS=4800
fi

log()  { print -r -- "==> $*"; }
fail() { print -r -- "!! $*" >&2; CHECK_LINE="CHECK UI: ERROR ($*)"; exit 2; }

source "${0:A:h}/vm-lib.zsh"

# zsh does not run an EXIT trap when the process is killed by an uncaught
# INT/TERM/HUP -- the shell terminates directly on the default signal
# disposition (exit code 130/143/129) without ever reaching the `exit`
# builtin that EXIT traps hook. Trapping each signal explicitly (next to
# early_exit, above) and calling
# `exit <code>` from inside it converts that into a real `exit`, which does
# run the EXIT trap -- so cleanup fires either way. cleanup() is written to
# be idempotent (every step is guarded and best-effort).
cleanup() {
  local rc=$?
  # Cleanup is best-effort: no command failure below may cut it short, so
  # disable errexit for the rest of this function rather than relying on
  # every individual command being guarded correctly. A trap that doesn't
  # call `exit` itself still exits the process with the status that was
  # active when the trap fired ($rc, captured above), not whatever a later
  # command inside the trap sets $? to -- verified with a scratch script.
  set +e
  trap - EXIT
  # Ignore, don't restore-to-default: a second Ctrl-C arriving while
  # `tart stop` (below) is still working must not abort cleanup before
  # `tart delete` runs, which `trap -` would allow (default disposition
  # kills the process immediately).
  trap '' INT TERM HUP
  log "Cleaning up (exit $rc)"
  # Give the Tart slot back before the slower teardown, so a waiting session
  # starts sooner. Not fatal if missed: leases are pid-stamped and the next
  # acquire prunes ours.
  vm_lease_release
  # The backgrounded `tart run` (below) is a background job, so the shell
  # set its SIGINT disposition to ignored when launching it. Ctrl-C can't be
  # relied on to stop it either way -- tart handles signals itself, and a
  # background job starts with SIGINT ignored regardless of that -- so it is
  # killed explicitly, before `tart delete`, or it keeps the VM's
  # virtualization session alive underneath the delete.
  if [[ -n "${TEST_PID:-}" ]]; then
    vm_bounded_kill "$TEST_PID" "test-exec"
    unset TEST_PID
  fi
  if [[ -n "${CLONE:-}" ]]; then
    # --timeout 30 is tart's own bound on graceful-then-forceful shutdown;
    # confirmed present via `tart stop --help` (default: 30).
    tart stop "$CLONE" --timeout 30 >/dev/null 2>&1 || true
  fi
  if [[ -n "${TART_RUN_PID:-}" ]]; then
    vm_bounded_kill "$TART_RUN_PID" "tart-run"
    unset TART_RUN_PID
  fi
  vm_memory_release
  if [[ -n "${CLONE:-}" ]]; then
    tart delete "$CLONE" >/dev/null 2>&1 || true
  fi
  [[ -n "${EXPORT:-}" ]] && rm -rf "$EXPORT"
  # Printed last, after the cleanup log lines, so the ALL-CAPS result line
  # stays the final line of output.
  finish_check_line $rc
  exit $?
}
LEASE_ID=""
trap cleanup EXIT

# --- Preflight ---------------------------------------------------------------

command -v tart >/dev/null || fail "Tart is not installed (brew install cirruslabs/cli/tart)"
tart list | awk '{ print $2 }' | grep -qx "$GOLDEN" || fail "Golden image '$GOLDEN' not found (it is resolved with tart-golden; see docs/ui-testing-vm.md, \"The golden image\")"

[[ -d "$SLIDINGTABS_REPO/.git" ]] || fail "SlidingTabs repo not found at $SLIDINGTABS_REPO — BattyKit/Package.swift depends on it via a local path"

# A SIGKILL skips the trap, so sweep stale clones first (see
# vm_sweep_stale_clones in tools/vm-lib.zsh for why this comes before the wait).
vm_sweep_stale_clones "$PREFIX" "$GOLDEN" "$CLONE"

vm_wait_for_free_slot || fail "$VM_LIB_ERROR"

free_kb=$(df -k / | awk 'NR == 2 { print $4 }')
(( free_kb / 1024 / 1024 >= 20 )) || fail "Only $((free_kb / 1024 / 1024)) GiB free on / — need at least 20 GiB"

# --- Memory (memory-signal protocol, as in Changeover's/Curator's run-ui-tests-vm.sh) ---

need_bytes=$(( (GUEST_MEM_MB + 4096) * 1024 * 1024 ))
avail_bytes=$(vm_memory_available_bytes)
if (( avail_bytes < need_bytes )); then
  log "Host memory short ($(( avail_bytes / 1073741824 )) GiB of $(( need_bytes / 1073741824 )) GiB) — requesting via the memory-signal protocol"
  set +e; vm_memory_request_and_wait "$need_bytes" run-ui-tests-vm-batty run-ui-tests-vm "Batty UI-test VM needs guest RAM plus build headroom"; mem_rc=$?; set -e
  (( mem_rc == 0 )) || fail "Memory request not fulfilled (rc=$mem_rc). Free memory (e.g. unload LM Studio models, see ~/Developer/Homelab/cameron/lm-studio-memory.md) and retry."
  avail_bytes=$(vm_memory_available_bytes)
  (( avail_bytes >= need_bytes )) || fail "Observer signaled ready but memory is still short"
fi

# --- Export a clean snapshot of both repos -----------------------------------
#
# Kept as tar files, NOT extracted on the host. Tart's virtio-fs share does
# not pass symlinks through (the same limitation the shared host doc
# documents for copying Xcode.app in): this repo commits a real symlink
# (.cursor/skills/quest), and extracting the export on the host, then
# `cp -R`-ing the resulting tree into the guest over the read-only share,
# failed with "Too many levels of symbolic links". A single regular tar
# file crosses the share fine; extraction happens locally on the guest's
# own disk instead, where a local symlink is unremarkable.

log "Exporting Batty HEAD to $EXPORT/batty.tar"
git -C "$REPO" archive -o "$EXPORT/batty.tar" HEAD
log "Exporting SlidingTabs HEAD to $EXPORT/slidingtabs.tar (BattyKit's local path dependency)"
git -C "$SLIDINGTABS_REPO" archive -o "$EXPORT/slidingtabs.tar" HEAD

# Read from the archive the guest builds, so the list matches what is tested.
if ! python3 "$REPO/tools/ui-test-list.py" --tar "$EXPORT/batty.tar" "$@" \
    > "$EXPORT/expected-tests.txt" 2> "$EXPORT/expected-tests.err"; then
  list_error="$(tail -n 1 "$EXPORT/expected-tests.err")"
  fail "${list_error:-ui-test-list.py failed}"
fi
log "Selected $(grep -c . "$EXPORT/expected-tests.txt") tests in $(cut -d/ -f1 "$EXPORT/expected-tests.txt" | sort -u | grep -c .) classes"

# --- Wait for a Tart slot ----------------------------------------------------
# One host, several repos and sessions. `tart-lease` admits at most two guests
# and only grants the second when memory allows. Acquired after the
# memory-signal work so it sees memory the observer just freed.
# See Homelab protocols/tart-lease/PROTOCOL.md

vm_lease_acquire batty

# --- Clone and boot ----------------------------------------------------------

# Created before booting (not just before "Results back" below) so the
# guest's tart-run log can be written here instead of under $EXPORT, which
# cleanup removes -- a boot-timeout failure needs that log to survive it.
mkdir -p "$RESULTS_DIR"
cp "$EXPORT/expected-tests.txt" "$RESULTS_DIR/expected-tests.txt"

log "Cloning $GOLDEN → $CLONE"
tart clone "$GOLDEN" "$CLONE"

if (( DEMO )); then
  # The disposable clone only; the golden image is never touched.
  log "Demo mode: setting $CLONE's display to $DEMO_DISPLAY"
  tart set "$CLONE" --display "$DEMO_DISPLAY" || fail "tart set --display failed"
fi

vm_boot "$CLONE" "$EXPORT" "$RESULTS_DIR/tart-run.log" "$BOOT_TIMEOUT_SECS" || fail "$VM_LIB_ERROR"

# --- In the guest ------------------------------------------------------------

log "Extracting source into the guest (locally, from the tar files on the read-only share)"
tart exec "$CLONE" /bin/zsh -lc "
  rm -rf $GUEST_ROOT $GUEST_RESULTS
  mkdir -p $GUEST_BATTY $GUEST_ROOT/SlidingTabs $GUEST_RESULTS
  tar -xf '/Volumes/My Shared Files/run/batty.tar' -C $GUEST_BATTY
  tar -xf '/Volumes/My Shared Files/run/slidingtabs.tar' -C $GUEST_ROOT/SlidingTabs
  print -r -- '#include \"Beta.xcconfig\"' > $GUEST_BATTY/Configuration/Active.xcconfig
"

# XCTest records every UI test but stores the recording with the scheme's
# default attachment lifetime, deleteOnSuccess, so a passing test leaves none
# (#0448). BATTY_UI_KEEP_RECORDINGS=1 sets both lifetimes to keepAlways on the
# guest's own copy of the scheme -- the tracked scheme is never touched, and a
# run without the switch is unchanged. Bundles grow to hundreds of MB; see
# pull_results for the matching bound.
KEEP_RECORDINGS=0
if [[ "${BATTY_UI_KEEP_RECORDINGS:-}" == "1" ]]; then
  KEEP_RECORDINGS=1
  log "BATTY_UI_KEEP_RECORDINGS=1: keeping screen recordings for passing tests too"
  tart exec "$CLONE" /bin/zsh -lc "
    f='$GUEST_BATTY/Batty.xcodeproj/xcshareddata/xcschemes/Batty UI Tests.xcscheme'
    /usr/bin/sed -i '' 's|<TestAction\$|<TestAction systemAttachmentLifetime = \"keepAlways\" userAttachmentLifetime = \"keepAlways\"|' \"\$f\"
    [[ \$(/usr/bin/grep -c 'systemAttachmentLifetime = \"keepAlways\"' \"\$f\") == 1 ]]" \
    || { log "Could not enable recording retention in the guest scheme"; CHECK_LINE="CHECK UI: ERROR (could not enable recording retention)"; exit 2; }
fi

# Build the -only-testing args. Default to the UI target only, so this
# run doesn't re-run BattyKitTests/BattyTests (already covered on the host
# by ./build.sh unit). Positional args replace the default, matching
# today's ./build.sh ui BattyUITests/<Class>[/<test>] convention.
TEST_FILTER_ARGS=()
if (( $# == 0 )); then
  TEST_FILTER_ARGS=(-only-testing:BattyUITests)
else
  for spec in "$@"; do
    # The args are joined into a guest zsh command, where a bare () is a
    # syntax error.
    TEST_FILTER_ARGS+=(-only-testing:"${spec%\(\)}")
  done
fi

# ViewGalleryTests (#0451) is on request only: it skips unless the runner sees
# BATTY_UI_GALLERY=1, which `xcodebuild` forwards from a TEST_RUNNER_ variable.
# Only a filter that names the class turns it on, so a plain run is unaffected.
GALLERY_ENV=""
for spec in "$@"; do
  [[ "$spec" == *ViewGalleryTests* ]] && GALLERY_ENV="TEST_RUNNER_BATTY_UI_GALLERY=1"
done

DEMO_ENV=""
if (( DEMO )); then
  for spec in "$@"; do
    [[ "$spec" == *DemoSceneTests* ]] && DEMO_ENV="TEST_RUNNER_BATTY_UI_DEMO=1"
  done
  # The hero screenshot scene (#1031) runs only when a filter names it, so a
  # clip recording of the whole class skips it.
  for spec in "$@"; do
    [[ "$spec" == *testHeroShot* ]] && DEMO_ENV="$DEMO_ENV TEST_RUNNER_BATTY_UI_HERO=1"
  done
fi

log "Running UI tests in the guest (this runs XCUITest inside the VM only)"
# The "Batty UI Tests" scheme's Test action holds only BattyUITests -- the
# "Batty (Beta)" scheme's own Test action was deliberately narrowed to
# BattyKitTests/BattyTests (#0412), because xcodebuild's test action builds
# every Testable listed in a scheme regardless of -only-testing filters, so
# leaving BattyUITests there made a "Batty (Beta)" test run (then also
# ./build.sh unit's path) try (and fail, at the host guard) to build it too.
#
# Run backgrounded and `wait`ed rather than as this script's direct
# foreground command: with the `tart run` background job (above) also
# alive, zsh defers a trapped INT/TERM/HUP until the current foreground
# external command exits on its own -- verified with a scratch script --
# so a plain foreground `tart exec ... test` would make Ctrl-C during the
# ~10-minute test phase wait for it to finish before cleanup ran. `wait`
# on an explicit background PID does not have that problem. vm_run_guest_step
# below goes one step further: it polls the background PID with `kill -0`
# and `sleep 2` rather than `wait`ing on it outright, so a wedged
# `tart exec` can be killed at a host-side bound.
# Build first, start the app's embedded broker (#0419), then test without
# rebuilding: the broker's absolute path only exists once the app is built, and
# a fresh guest has never opted in through Settings, so without this step every
# XPC verb fails (see tools/vm-guest-broker.sh). -derivedDataPath pins where the
# built app lands. A failed bootstrap is logged to broker-diagnostics.log and
# does not stop the run.
GUEST_DD="$GUEST_ROOT/DerivedData"
GUEST_APP="$GUEST_DD/Build/Products/Debug/Batty Beta.app"
# Guest-side hard bound: SIGALRM survives exec, so nothing run through this can
# outlive its limit even if the guest command blocks on a prompt.
GUEST_TMO='/usr/bin/perl -e "alarm shift; exec @ARGV" --'

# Best-effort, bounded pull of whatever the guest has so far, so a later hang
# or timeout still returns the earlier steps' output. $1 selects what: all
# (default), logs (everything but UITests.xcresult) or bundle (only it).
# Returns non-zero on failure, after logging the cause; step_rc is preserved.
# A failed pass can leave a partial file behind from a truncated archive.
pull_results() {
  local what="${1:-all}" tarball="$EXPORT/pull.tar" saved_rc=$step_rc rc=0 cause=""
  local guest_secs=300 host_secs=330 src="."
  [[ "$what" == logs ]] && src="--exclude ./UITests.xcresult ."
  if [[ "$what" == bundle ]]; then
    src="./UITests.xcresult"
    guest_secs=600; host_secs=660
  fi
  (( KEEP_RECORDINGS )) && { guest_secs=600; host_secs=660 }
  (( DEMO )) && { guest_secs=1500; host_secs=1560 }
  if [[ "$what" == bundle ]]; then
    tart exec "$CLONE" /bin/zsh -lc "[[ -e $GUEST_RESULTS/UITests.xcresult ]] || exit 0; $GUEST_TMO $guest_secs tar -C $GUEST_RESULTS -cf - $src" > "$tarball" 2>/dev/null &
  else
    tart exec "$CLONE" /bin/zsh -lc "$GUEST_TMO $guest_secs tar -C $GUEST_RESULTS -cf - $src" > "$tarball" 2>/dev/null &
  fi
  TEST_PID=$!
  vm_wait_bounded $host_secs "result pull"
  if (( step_rc == 124 )); then
    cause="host bound of ${host_secs}s hit"
  elif (( step_rc != 0 )); then
    cause="tart exec exit $step_rc"
  fi
  if [[ -s "$tarball" ]]; then
    tar -x -C "$RESULTS_DIR" -f "$tarball" 2>/dev/null || rc=$?
    (( rc )) && [[ -z "$cause" ]] && cause="tar -x exit $rc (partial archive)"
  fi
  rm -f "$tarball"
  step_rc=$saved_rc
  if [[ -n "$cause" ]]; then
    log "Results pull from the guest failed ($what): $cause"
    return 1
  fi
  return 0
}

set +e
if (( DEMO )); then
  log "Demo mode: guest setup (repos, toolchains, shell) -- network heavy"
  vm_run_guest_step 2700 "
    export DEMO_HIDPI='${BATTY_UI_DEMO_HIDPI:-}'
    $GUEST_TMO 2600 /bin/zsh $GUEST_BATTY/tools/demo/guest-setup.sh '$GUEST_APP' ${BATTY_UI_DEMO_REPOS:-} < /dev/null 2>&1 | tee $GUEST_RESULTS/demo-setup.log
    exit 0"
  pull_results
  if [[ "${BATTY_UI_DEMO_SETUP_ONLY:-}" == "1" ]]; then
    log "BATTY_UI_DEMO_SETUP_ONLY=1: stopping after the guest setup; log in $RESULTS_DIR/demo-setup.log"
    exit 0
  fi
fi
# SwiftPM's repository cache occasionally fails on a fresh clone (exit 74); one
# bounded retry. A persistent failure still surfaces in the build step below.
vm_run_guest_step 700 "
  cd $GUEST_BATTY
  for attempt in 1 2; do
    $GUEST_TMO 300 xcodebuild -workspace Batty.xcworkspace -scheme 'Batty UI Tests' -resolvePackageDependencies && break
    print -r -- \"package resolution attempt \$attempt failed\"
  done
  exit 0"
vm_run_guest_step $BUILD_HOST_SECS "
  cd $GUEST_BATTY
  $GUEST_TMO $BUILD_GUEST_SECS xcodebuild -workspace Batty.xcworkspace -scheme 'Batty UI Tests' \
    -destination 'platform=macOS' -derivedDataPath $GUEST_DD \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    BATTY_ENTITLEMENTS=Batty/Batty-local.entitlements PROVISIONING_PROFILE_SPECIFIER= \
    build-for-testing 2>&1 | tee $GUEST_RESULTS/xcodebuild-build.log
  exit \${pipestatus[1]}"
build_rc=$step_rc
pull_results
if (( build_rc != 0 )); then
  test_rc=$build_rc
else
  vm_run_guest_step 150 "
    ls -la '$GUEST_APP' > $GUEST_RESULTS/broker-bootstrap.out 2>&1
    $GUEST_TMO 90 /bin/zsh $GUEST_BATTY/tools/vm-guest-broker.sh '$GUEST_APP' $GUEST_RESULTS/broker-diagnostics.log < /dev/null >> $GUEST_RESULTS/broker-bootstrap.out 2>&1
    print -r -- \"bootstrap script rc=\$?\" >> $GUEST_RESULTS/broker-bootstrap.out"
  pull_results
  vm_run_guest_step $TEST_HOST_SECS "
    cd $GUEST_BATTY
    /usr/bin/env $GALLERY_ENV $DEMO_ENV $GUEST_TMO $TEST_GUEST_SECS xcodebuild -workspace Batty.xcworkspace -scheme 'Batty UI Tests' \
      -destination 'platform=macOS' -derivedDataPath $GUEST_DD \
      -resultBundlePath $GUEST_RESULTS/UITests.xcresult \
      ${TEST_FILTER_ARGS[*]} \
      CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
      BATTY_ENTITLEMENTS=Batty/Batty-local.entitlements PROVISIONING_PROFILE_SPECIFIER= \
      test-without-building 2>&1 | tee $GUEST_RESULTS/xcodebuild.log
    exit \${pipestatus[1]}" "$RESULTS_DIR/xcodebuild-stream.log"
  test_rc=$step_rc
fi
set -e

# --- The app's own warnings and crashes --------------------------------------
# SwiftUI/AppKit state-flow problems ("Modifying state during view update",
# AttributeGraph cycles) surface only in the log, and a crash only in a
# crash report. Keep both with the results.

vm_run_guest_step 300 "
  $GUEST_TMO 120 /usr/bin/log show --last 30m --info --style compact \
    --predicate 'process CONTAINS \"Batty\" AND (messageType == error OR messageType == fault OR category == \"AppXPCCoordinator\" OR category == \"BrokerAgentController\" OR subsystem BEGINSWITH \"com.apple.SwiftUI\" OR subsystem == \"com.apple.AttributeGraph\")' \
    > $GUEST_RESULTS/app-warnings.log 2>&1
  $GUEST_TMO 120 /usr/bin/log show --last 30m --info --style compact \
    --predicate 'eventMessage CONTAINS \"deny(\" OR subsystem == \"com.apple.sandbox.reporting\"' \
    > $GUEST_RESULTS/sandbox-denials.log 2>&1
  mkdir -p $GUEST_RESULTS/crashes
  cp ~/Library/Logs/DiagnosticReports/Batty*.ips $GUEST_RESULTS/crashes/ 2>/dev/null || true"

# --- The app's carried-over guest state (#0444) -------------------------------
# Everything the app persists in the guest survives from one launch to the
# next for the whole run, so a launch-time failure cascade has to be read
# against the state it inherited. Captured as it stands at the end of the run,
# plus the app's own info-level log (the filtered log above keeps only
# errors/faults). Small by design: defaults, the saved-state and Application
# Support listings, the name cache, and the app subsystem's log.

vm_run_guest_step 200 "
  mkdir -p $GUEST_RESULTS/guest-state
  $GUEST_TMO 30 /usr/bin/defaults read co.sstools.Batty.beta > $GUEST_RESULTS/guest-state/defaults.txt 2>&1
  ls -laR ~/Library/Saved\\ Application\\ State/co.sstools.Batty.beta.savedState > $GUEST_RESULTS/guest-state/saved-state-listing.txt 2>&1
  ls -laR ~/Library/Application\\ Support/Batty\\ Beta > $GUEST_RESULTS/guest-state/app-support-listing.txt 2>&1
  cp ~/Library/Application\\ Support/Batty\\ Beta/session-name-cache.json $GUEST_RESULTS/guest-state/ 2>/dev/null
  $GUEST_TMO 120 /usr/bin/log show --last 30m --info --debug --style compact \
    --predicate 'subsystem BEGINSWITH \"co.sstools.Batty\"' \
    > $GUEST_RESULTS/guest-state/app-info.log 2>&1"

# AppKit/SwiftUI's own decisions (state restoration, scene creation) log under
# system subsystems, not the app's. That log is hundreds of thousands of lines,
# so it is opt-in: BATTY_UI_FULL_APP_LOG=1 tools/run-ui-tests-vm.sh ... (#0444
# found its root cause there).
if [[ "${BATTY_UI_FULL_APP_LOG:-}" == "1" ]]; then
  vm_run_guest_step 400 "
    $GUEST_TMO 300 /usr/bin/log show --last 30m --info --debug --style compact \
      --predicate 'process == \"Batty Beta\"' \
      > $GUEST_RESULTS/guest-state/app-all-processes.log 2>&1"
fi

# --- Results back -------------------------------------------------------------
# $RESULTS_DIR already exists (created before boot, see "Clone and boot"
# above) and already holds tart-run.log; this adds the guest-side results
# alongside it.

log "Pulling results into $RESULTS_DIR"
# Bounded (see pull_results), logs first so they can't be lost behind the
# result bundle, each pass retried once. The exit status comes from the
# CHECK UI classification below; a failed pull is reported there (as
# --missing), never silently read past. `|| X=1` keeps a pass that fails twice
# from tripping errexit, and records it: whatever that pass left on disk may
# be a partial file and is treated as not retrieved.
LOGS_PULL_FAILED=0
BUNDLE_PULL_FAILED=0
pull_results logs || pull_results logs || LOGS_PULL_FAILED=1
pull_results bundle || pull_results bundle || BUNDLE_PULL_FAILED=1

print ""
if (( test_rc == 0 )); then
  log "RESULT: TEST SUCCEEDED"
elif (( test_rc == 142 || test_rc == 124 )); then
  # 142 is the guest's alarm (128 + SIGALRM), 124 the host's bound.
  log "RESULT: TEST CUT OFF (exit $test_rc)"
else
  log "RESULT: TEST FAILED (exit $test_rc)"
fi
missing=()
report_args=()
if (( build_rc != 0 )); then
  report_args=(--step "build step" --guest-limit "$BUILD_GUEST_SECS" --host-limit "$BUILD_HOST_SECS")
  summary_log="$RESULTS_DIR/xcodebuild-build.log"
  if (( LOGS_PULL_FAILED )) || [[ ! -f "$summary_log" ]]; then
    missing+=(xcodebuild-build.log)
  fi
else
  report_args=(--step "test step" --guest-limit "$TEST_GUEST_SECS" --host-limit "$TEST_HOST_SECS"
    --expected "$RESULTS_DIR/expected-tests.txt")
  # The test step ran: never read the build log for its result.
  summary_log="$RESULTS_DIR/xcodebuild.log"
  if (( LOGS_PULL_FAILED )) || [[ ! -f "$summary_log" ]]; then
    if [[ -s "$RESULTS_DIR/xcodebuild-stream.log" ]]; then
      log "xcodebuild.log was not fully retrieved from the guest; reading the host's copy of the streamed test output (xcodebuild-stream.log)"
      summary_log="$RESULTS_DIR/xcodebuild-stream.log"
    else
      missing+=(xcodebuild.log)
    fi
  fi
  if (( BUNDLE_PULL_FAILED )) || [[ ! -e "$RESULTS_DIR/UITests.xcresult" ]]; then
    missing+=(UITests.xcresult)
  fi
fi
missing_args=()
for m in "${missing[@]}"; do missing_args+=(--missing "$m"); done
crashes=( "$RESULTS_DIR"/crashes/*.ips(N) )
(( ${#crashes} )) && log "CRASH REPORTS: ${#crashes} in $RESULTS_DIR/crashes/"
warnings="$(grep -c -i -E "modifying state during view update|multiple times per frame|attributegraph: cycle|publishing changes from within view updates|geometry action is cycling|constraint|exception" "$RESULTS_DIR/app-warnings.log" 2>/dev/null || true)"
log "SwiftUI/AppKit warnings in the app's log: ${warnings:-0} (see app-warnings.log)"

print ""
log "Result bundle: $RESULTS_DIR/UITests.xcresult"
log "Full log:      $summary_log"

set +e
check_out="$(python3 "$REPO/tools/check-report.py" --stage ui --log "$summary_log" \
  --rc "$test_rc" --xcresult "$RESULTS_DIR/UITests.xcresult" --duration "$SECONDS" \
  "${report_args[@]}" "${missing_args[@]}")"
check_rc=$?
set -e
if [[ -z "$check_out" ]]; then
  CHECK_LINE="CHECK UI: ERROR (check-report.py produced no output, exit $check_rc)"
  exit 2
fi
check_lines=( "${(@f)check_out}" )
(( ${#check_lines} > 1 )) && print -rl -- "${(@)check_lines[1,-2]}"
CHECK_LINE="${check_lines[-1]}"
exit "$check_rc"
