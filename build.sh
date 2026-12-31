#!/usr/bin/env zsh
# build.sh — the single entry point for building and testing Batty.
#
# Everything defaults to the "Batty (Beta)" scheme. Beta is the variant you
# develop and test against: it builds "Batty Beta.app" under the bundle id
# co.sstools.Batty.beta, so it never collides with the Prod app the user
# keeps running from /Applications. Prod is only for release builds, and
# only via the `release` action below.
#
# Usage:
#   ./build.sh [--verbose]         build (Beta)
#   ./build.sh clean               clean (Beta)
#   ./build.sh unit [--full] [Suite[/test()] ...]
#                                  the test targets of BattyKit, via the BattyKit Unit Tests scheme;
#                                  does not build the app; no UI, no machine lock.
#                                  If all filters are in one test target, only that one is
#                                  built and run; <Target>/<Suite> says which target is meant
#                                  (tools/unit-targets.py finds it, and refuses a wrong name);
#                                  --full also runs slow tests (BATTY_FULL_TESTS=1)
#   ./build.sh ui [target ...]     UI tests — ONLY inside a disposable Tart VM
#                                  (delegates to tools/run-ui-tests-vm.sh, #0412)
#   ./build.sh ui-typecheck        type-check BattyUITests on the host with
#                                  `swiftc -typecheck` (#0442) — catches Swift 6
#                                  strict-concurrency errors before a VM run;
#                                  builds nothing, signs nothing, runs no xctest
#   ./build.sh run                 build, then launch the built Batty Beta.app
#   ./build.sh release [args]      build with the Prod scheme, for release only
#   ./build.sh package [--sign [--notarize]]
#                                  package a Batty Beta.app to install alongside Prod;
#                                  --sign --notarize makes a notarized dist/Batty-Beta-<sha>.dmg
#                                  (delegates to scripts/build-beta.sh)
#                                  the package's CFBundleVersion is the UTC build number (YYYYMMDDHHMM)
#
# Result contract (build, unit, ui-typecheck):
#
#   Full tool output is captured to build/checks/<stage>-<timestamp>.log, not
#   the terminal. tools/check-report.py prints a short tail ending in one
#   ALL-CAPS line, `CHECK <STAGE>: PASSED|FAILED|ERROR [(detail)]`, and the
#   script exits 0 (passed), 1 (build or test failure) or 2 (could not run:
#   no tests ran, no test summary, missing tool, interrupted, or
#   tools/unit-watch.py found the test process suspended, #1220). On FAILED a
#   digest goes to <log>.failures.txt and is summarized by Haiku.
#
#   --verbose / BATTY_CHECK_VERBOSE=1   also stream the full log (for humans)
#   BATTY_CHECK_SUMMARY=0               print the raw digest, skip Haiku
#   BATTY_CHECK_SUMMARY_TIMEOUT=<secs>  Haiku timeout (default 90)
#   BATTY_UNIT_PROCESSES=<n>            test processes at once in a whole unit run; 1, the default,
#                                       is a plain `xcodebuild test`, and so is a run with a filter
#   BATTY_MIN_FREE_GB=<GB>              build and unit end with ERROR when less is free
#                                       on the disk (default 15; 0 turns the check off)
#
# Any other action is passed through to xcodebuild under the Beta scheme,
# so `./build.sh archive`, `./build.sh analyze`, etc. still work.
#
# Configuration/Active.xcconfig
#
#   Prod vs Beta is selected by Configuration/Active.xcconfig, a gitignored
#   file that #includes one of Prod.xcconfig / Beta.xcconfig. The scheme
#   pre-action that normally sets it runs *after* xcodebuild has already
#   resolved build settings, so it lags one invocation behind (#0280). This
#   script therefore selects the variant itself before invoking xcodebuild,
#   and restores whatever was there on every exit path -- so no build ever
#   silently produces the other variant, and no run leaves the repo pointed
#   somewhere the next one will trip over.

set -euo pipefail

REPO="${0:A:h}"
cd "$REPO"

WORKSPACE="Batty.xcworkspace"
DESTINATION="platform=macOS"
BETA_SCHEME="Batty (Beta)"
PROD_SCHEME="Batty (Prod)"
BETA_APP_NAME="Batty Beta"

zmodload zsh/datetime

VERBOSE=0
[[ "${BATTY_CHECK_VERBOSE:-0}" == "1" ]] && VERBOSE=1
typeset -a ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--verbose" ]]; then
        VERBOSE=1
    else
        ARGS+=("$arg")
    fi
done
set -- "${ARGS[@]}"

ACTION="${1:-build}"

# Runs `cleanup` on every way out, also when a signal comes while a function runs.
source "$REPO/tools/exit-lib.zsh"

# Set while run_check owns a stage, so an interrupted run still ends with that
# stage's CHECK line.
CHECK_STAGE=""
# What must have a result, for the unit stage: the test targets, or the filters that chose the tests.
typeset -a CHECK_RAN=()
# How many test processes the unit stage runs at once. With more than one,
# tools/unit-processes.py watches each of them.
UNIT_PROCESSES=1
WATCHER=""
stop_watcher() {
    [[ -n "$WATCHER" ]] || return 0
    kill "$WATCHER" 2>/dev/null || true
    wait "$WATCHER" 2>/dev/null || true
    WATCHER=""
}

log() { print -r -- "==> $*"; }

# run_tool <cmd...>: in the background and waited for, because zsh runs a signal
# trap only after a foreground command has ended, which for a build can be
# minutes. Its output goes to TOOL_LOG if that is set, and with VERBOSE
# to both.
TOOL_LOG=""
run_tool() {
    local rc=0
    if [[ -z "$TOOL_LOG" ]]; then
        group_start "$@"
    elif (( VERBOSE )); then
        # pipefail, so the status is the command's.
        group_start /bin/zsh -f -o pipefail -c 'log=$1; shift; "$@" 2>&1 | /usr/bin/tee "$log"' build.sh "$TOOL_LOG" "$@"
    else
        group_start /bin/zsh -f -c 'log=$1; shift; exec "$@" > "$log" 2>&1' build.sh "$TOOL_LOG" "$@"
    fi
    wait "$GROUP_PID" || rc=$?
    # What it left running is not ours to end: a build service serves other builds.
    GROUP_PID=""
    return $rc
}

# The Active.xcconfig found on entry is put back once SAVED is set; only after
# the build has ended, which could still read the file, and not over a change
# that somebody made meanwhile: then it isn't what select_variant wrote.
ACTIVE_XCCONFIG="$REPO/Configuration/Active.xcconfig"
ACTIVE_XCCONFIG_SAVED=0
ACTIVE_XCCONFIG_BACKUP=""
ACTIVE_XCCONFIG_OURS=""
cleanup() {
    stop_watcher
    group_adopt
    group_end build
    if (( ACTIVE_XCCONFIG_SAVED )) && [[ -z "$ACTIVE_XCCONFIG_OURS" || "$(cat "$ACTIVE_XCCONFIG" 2>/dev/null)" == "$ACTIVE_XCCONFIG_OURS" ]]; then
        if [[ -n "$ACTIVE_XCCONFIG_BACKUP" ]]; then cp "$ACTIVE_XCCONFIG_BACKUP" "$ACTIVE_XCCONFIG"; else rm -f "$ACTIVE_XCCONFIG"; fi
    fi
    [[ -n "$ACTIVE_XCCONFIG_BACKUP" ]] && rm -f "$ACTIVE_XCCONFIG_BACKUP"
    (( INTERRUPTED )) && [[ -n "$CHECK_STAGE" ]] && print "CHECK ${(U)CHECK_STAGE}: ERROR (interrupted)"
    return $1
}
EXIT_HANDLER=cleanup

# run_check <stage> <xcresult-or-empty> <cmd...>: run cmd with its output
# captured to build/checks/, then let tools/check-report.py print the tail and
# decide the 0/1/2 status.
run_check() {
    local stage="$1" xcresult="$2"
    shift 2
    local stage_upper="${(U)stage}"
    if ! command -v python3 >/dev/null 2>&1; then
        print "CHECK $stage_upper: ERROR (python3 not found)"
        return 2
    fi
    mkdir -p "$REPO/build/checks"
    local log="$REPO/build/checks/$stage-$(date +%Y%m%d-%H%M%S)-$$.log"
    local start=$EPOCHREALTIME rc=0
    CHECK_STAGE="$stage"
    local stalled="$log.stalled.txt"
    export BATTY_CHECK_LOG="$log"
    if [[ "$stage" == unit ]] && (( UNIT_PROCESSES == 1 )); then
        # Ends the run when macOS has suspended its test process (#1220).
        python3 "$REPO/tools/unit-watch.py" --parent $$ --log "$log" </dev/null >/dev/null 2>&1 &
        WATCHER=$!
    fi
    TOOL_LOG="$log"
    run_tool "$@" || rc=$?
    TOOL_LOG=""
    if [[ -n "$WATCHER" ]] && grep -q '^ended=yes$' "$stalled" 2>/dev/null; then
        # It ended the run and is making sure that no process of it is left.
        wait "$WATCHER" 2>/dev/null || true
        WATCHER=""
    fi
    stop_watcher
    local duration=$(( EPOCHREALTIME - start ))
    local -a extra=()
    [[ -n "$xcresult" ]] && extra=(--xcresult "$xcresult")
    [[ -f "$stalled" ]] && extra+=(--stalled "$stalled")
    local ran
    for ran in "${CHECK_RAN[@]}"; do extra+=(--must-run "$ran"); done
    local check_rc=0
    python3 "$REPO/tools/check-report.py" --stage "$stage" --log "$log" \
        --rc "$rc" --duration "$duration" "${extra[@]}" || check_rc=$?
    CHECK_STAGE=""
    return $check_rc
}

# require_disk <stage>: a full disk breaks more than the build that filled it (#1321).
require_disk() {
    local stage="${(U)1}" limit="${BATTY_MIN_FREE_GB:-15}" kb gb
    if [[ "$limit" != <-> ]]; then
        print "CHECK $stage: ERROR (BATTY_MIN_FREE_GB must be a whole number of GB)"
        return 2
    fi
    kb="$(df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 }')" || kb=""
    [[ "$kb" == <-> ]] || return 0
    gb=$(( kb * 1024 / 1000000000 ))
    (( gb < limit )) || return 0
    print "CHECK $stage: ERROR (only $gb GB free on the disk; free some space first; BATTY_MIN_FREE_GB, now $limit, changes the limit)"
    return 2
}

if (( ${ARGS[(Ie)terminate]} )); then
    # At any position: xcodebuild would get the word as an action.
    print -u2 "build.sh: terminate was removed: quit Batty Beta with Cmd-Q"
    exit 2
fi

if [[ "$ACTION" == "ui-typecheck" ]]; then
    # #0442: the BattyUITests target refuses to build outside a Tart VM
    # (#0412's host-refusing build phase), so a Swift 6 strict-concurrency
    # error in UI-test code previously surfaced only after a full VM
    # export/clone/boot. `swiftc -typecheck` type-checks the same sources
    # against the real XCTest module without building a bundle, signing
    # anything, or running any test process. It mirrors BattyUITests'
    # actual Swift settings (read via `xcodebuild -target BattyUITests
    # -showBuildSettings`, not guessed) so it neither rejects code the VM
    # would accept nor accepts code the VM would reject.
    #
    # Dispatched here, before the Active.xcconfig snapshot below: this action
    # reads no xcconfig (swiftc never does), and restoring the file would
    # change its mtime and could clobber a concurrent variant switch.
    if ! command -v xcrun >/dev/null 2>&1; then
        print "CHECK UI-TYPECHECK: ERROR (xcrun not found -- install Xcode command line tools)"
        exit 2
    fi
    print "==> type-checking BattyUITests on the host (swiftc -typecheck)"
    PLATFORM_PATH="$(xcrun --sdk macosx --show-sdk-platform-path)"
    SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
    SOURCES=(BattyUITests/**/*.swift(N))
    if (( ${#SOURCES} == 0 )); then
        print "CHECK UI-TYPECHECK: ERROR (no BattyUITests/**/*.swift sources found)"
        exit 2
    fi
    run_check ui-typecheck "" xcrun swiftc -typecheck \
        -swift-version 6 \
        -default-isolation MainActor \
        -strict-concurrency=complete \
        -enable-upcoming-feature MemberImportVisibility \
        -D DEBUG \
        -module-name BattyUITests \
        -module-alias Testing=_Testing_Unavailable \
        -target "$(uname -m)-apple-macos15.6" \
        -sdk "$SDK_PATH" \
        -F "$PLATFORM_PATH/Developer/Library/Frameworks" \
        -I "$PLATFORM_PATH/Developer/usr/lib" \
        "${SOURCES[@]}" || exit $?
    exit 0
fi

# Snapshot Active.xcconfig exactly as found (including "absent" -- a fresh
# clone has none, and App.xcconfig's #include? tolerates that); cleanup
# restores it on every exit path.
if [[ -f "$ACTIVE_XCCONFIG" ]]; then
    ACTIVE_XCCONFIG_BACKUP="$(mktemp "${TMPDIR:-/tmp}/batty-active-xcconfig.XXXXXX")"
    cp "$ACTIVE_XCCONFIG" "$ACTIVE_XCCONFIG_BACKUP"
fi
ACTIVE_XCCONFIG_SAVED=1
# Before an `exec`, which runs no cleanup. The file is unchanged so far.
drop_snapshot() {
    ACTIVE_XCCONFIG_SAVED=0
    [[ -z "$ACTIVE_XCCONFIG_BACKUP" ]] || rm -f "$ACTIVE_XCCONFIG_BACKUP"
}

select_variant() {
    "$REPO/scripts/set-environment.sh" "$1" >/dev/null
    ACTIVE_XCCONFIG_OURS="$(<"$ACTIVE_XCCONFIG")"
}


case "$ACTION" in
    ui|test)
        # #0412: UI tests never run on this host -- XCTAutomationSupport
        # loads into every running GUI app testmanagerd can see, not just
        # the app under test, and that crashed the user's running Prod
        # Batty on 2026-09-12 (#0409). tools/run-ui-tests-vm.sh runs the
        # suite inside a disposable Tart VM instead; it owns Beta selection
        # and ad hoc signing for the guest build.
        shift
        print "==> UI tests (Beta, in a Tart VM) via tools/run-ui-tests-vm.sh"
        drop_snapshot
        exec "$REPO/tools/run-ui-tests-vm.sh" "$@"
        ;;

    package)
        shift
        print "==> packaging Batty Beta via scripts/build-beta.sh"
        drop_snapshot
        exec "$REPO/scripts/build-beta.sh" "$@"
        ;;

    build)
        (( $# > 0 )) && shift
        require_disk build || exit $?
        select_variant Beta
        print "==> xcodebuild build (Beta) — output captured"
        run_check build "" xcodebuild \
            -workspace "$WORKSPACE" \
            -scheme "$BETA_SCHEME" \
            -destination "$DESTINATION" \
            build "$@" || exit $?
        exit 0
        ;;

    unit)
        shift
        # --full enables the slow tier; any other dash option is an error;
        # everything else is a test filter.
        typeset -a FILTERS=()
        UNIT_TIER=""
        for f in "$@"; do
            if [[ "$f" == --full ]]; then
                UNIT_TIER="full, "
                export TEST_RUNNER_BATTY_FULL_TESTS=1
                continue
            fi
            if [[ "$f" == -* ]]; then
                print "CHECK UNIT: ERROR (unknown option $f)"
                exit 2
            fi
            FILTERS+=("$f")
        done
        # Per-test bound, in seconds. Swift Testing's .timeLimit can't stop a
        # thread blocked in a C call; testmanagerd samples and kills the test
        # process instead, and the run continues. The allowance also counts
        # time a test waits for the main actor, so it must be generous.
        UNIT_TEST_ALLOWANCE="${BATTY_UNIT_TEST_ALLOWANCE:-600}"
        if [[ "$UNIT_TEST_ALLOWANCE" != <-> ]] || (( UNIT_TEST_ALLOWANCE <= 0 )); then
            print "CHECK UNIT: ERROR (BATTY_UNIT_TEST_ALLOWANCE must be a whole number of seconds)"
            exit 2
        fi
        UNIT_PROCESSES="${BATTY_UNIT_PROCESSES:-1}"
        if [[ "$UNIT_PROCESSES" != <-> ]] || (( UNIT_PROCESSES <= 0 )); then
            print "CHECK UNIT: ERROR (BATTY_UNIT_PROCESSES must be a whole number, 1 or more)"
            exit 2
        fi
        (( ${#FILTERS} == 0 )) || UNIT_PROCESSES=1
        if ! command -v python3 >/dev/null 2>&1; then
            print "CHECK UNIT: ERROR (python3 not found)"
            exit 2
        fi
        # The scheme decides which targets are built, so it depends on the filters.
        UNIT_PLAN="$(python3 "$REPO/tools/unit-targets.py" "${FILTERS[@]}")" || {
            print "CHECK UNIT: ERROR (${UNIT_PLAN:-tools/unit-targets.py failed})"
            exit 2
        }
        UNIT_SCHEME=""
        typeset -a UNIT_ONLY=()
        for line in "${(f)UNIT_PLAN}"; do
            case "$line" in
                scheme=*) UNIT_SCHEME="${line#scheme=}" ;;
                targets=*) UNIT_TARGETS="${line#targets=}" ;;
                only=*) UNIT_ONLY+=("-only-testing:${line#only=}"); CHECK_RAN+=("${line#only=}") ;;
            esac
        done
        # Without a filter each target must have run a test, otherwise each filter.
        (( ${#CHECK_RAN} == 0 )) && CHECK_RAN=("${(s:,:)UNIT_TARGETS}")
        require_disk unit || exit $?
        select_variant Beta
        mkdir -p "$REPO/build/checks"
        XCRESULT="$REPO/build/checks/unit-$(date +%Y%m%d-%H%M%S)-$$.xcresult"
        rm -rf "$XCRESULT"
        UNIT_HOW=""
        (( UNIT_PROCESSES == 1 )) || UNIT_HOW=", up to $UNIT_PROCESSES processes"
        print "==> xcodebuild test (${UNIT_TIER}scheme $UNIT_SCHEME$UNIT_HOW) — output captured"
        # The first failure recorded in a newly linked test binary costs disk space
        # that grows with its symbols (#1321). So link without the debugger's
        # entries (-S) and without local symbols, except the test functions and
        # their async parts, which unit-watch.py and printed stacks name. Only
        # here: a run from Xcode keeps its breakpoints, and the app its symbols.
        UNIT_LDFLAGS="\$(inherited) -Xlinker -S -Xlinker -non_global_symbols_no_strip_list -Xlinker \"$REPO/tools/unit-keep-symbols.txt\""
        # The default on-failure diagnostics policy adds ~12 s after a full
        # passing run; check-report.py reads only the xcresult summary.
        typeset -a UNIT_BOTH=(-workspace "$WORKSPACE" -scheme "$UNIT_SCHEME" -destination "$DESTINATION"
            "OTHER_LDFLAGS=$UNIT_LDFLAGS")
        typeset -a UNIT_TESTING=(-collect-test-diagnostics never -test-timeouts-enabled YES
            -default-test-execution-time-allowance "$UNIT_TEST_ALLOWANCE"
            -maximum-test-execution-time-allowance "$UNIT_TEST_ALLOWANCE")
        if (( UNIT_PROCESSES == 1 )); then
            run_check unit "$XCRESULT" xcodebuild test "${UNIT_BOTH[@]}" \
                -resultBundlePath "$XCRESULT" "${UNIT_TESTING[@]}" "${UNIT_ONLY[@]}" || exit $?
        else
            typeset -a UNIT_FULL=()
            [[ -z "$UNIT_TIER" ]] || UNIT_FULL=(--full)
            run_check unit "$XCRESULT" python3 "$REPO/tools/unit-processes.py" \
                --processes "$UNIT_PROCESSES" --targets "$UNIT_TARGETS" --xcresult "$XCRESULT" "${UNIT_FULL[@]}" \
                "${(@)UNIT_TESTING/#/--test-only=}" -- "${UNIT_BOTH[@]}" || exit $?
        fi
        exit 0
        ;;

    release)
        shift
        select_variant Prod
        print "==> xcodebuild ${@:-build} (Prod — release only)"
        run_tool xcodebuild \
            -workspace "$WORKSPACE" \
            -scheme "$PROD_SCHEME" \
            -destination "$DESTINATION" \
            "${@:-build}"
        ;;

    run)
        select_variant Beta
        print "==> xcodebuild build (Beta), then launch"
        run_tool xcodebuild \
            -workspace "$WORKSPACE" \
            -scheme "$BETA_SCHEME" \
            -destination "$DESTINATION" \
            build
        APP_PATH=$(xcodebuild -workspace "$WORKSPACE" -scheme "$BETA_SCHEME" \
            -destination "$DESTINATION" -showBuildSettings build 2>/dev/null \
            | awk -F= '/[[:space:]]BUILT_PRODUCTS_DIR =/ {gsub(/^[[:space:]]+|[[:space:]]+$/,"",$2); print $2; exit}')
        if [[ -z "$APP_PATH" || ! -d "$APP_PATH/$BETA_APP_NAME.app" ]]; then
            print -u2 "build.sh: $BETA_APP_NAME.app not found under '$APP_PATH'"
            exit 1
        fi
        open "$APP_PATH/$BETA_APP_NAME.app"
        ;;

    *)
        select_variant Beta
        print "==> xcodebuild $* (Beta)"
        run_tool xcodebuild \
            -workspace "$WORKSPACE" \
            -scheme "$BETA_SCHEME" \
            -destination "$DESTINATION" \
            "$@"
        ;;
esac
