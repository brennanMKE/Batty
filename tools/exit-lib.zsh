# exit-lib.zsh — one cleanup on every way out of a zsh script. Sourced at the top
# level of a script, before anything that needs a cleanup.
#
# `trap cleanup EXIT` and `trap 'exit 130' INT` aren't enough in zsh 5.9 (#1297).
# With `set -e` on and a function running, the EXIT trap is skipped, both after a
# signal trap's `exit` and when `set -e` itself ends the script. So the traps here
# call the cleanup themselves.
#
# The script sets EXIT_HANDLER to the name of its cleanup function, and may change
# it later. The function gets the status, runs once, and returns the status to
# exit with. While it runs, HUP, INT, TERM and PIPE are ignored, also by the
# programs it starts; PIPE because Ctrl-C on `script | tee log` ends tee too.
# INTERRUPTED is 1 after a signal, and the status is 129, 130, 143 or 141.
#
# In a cleanup, end a subshell from a function in it with `exec /bin/sh -c 'exit n'`:
# zsh ignores `exit` there while the EXIT trap runs, and goes on.
#
# Not covered: `set -u` ending the script in a function, and SIGKILL.

EXIT_HANDLER=""
EXIT_BEGUN=0
INTERRUPTED=0

# A trap runs with the redirections of the function that it interrupts, so what a
# cleanup prints could end in /dev/null. cloexec: no program inherits these two.
zmodload zsh/system
sysopen -w -o cloexec -u EXIT_STDOUT /dev/fd/1 && sysopen -w -o cloexec -u EXIT_STDERR /dev/fd/2 || EXIT_STDOUT="" EXIT_STDERR=""

exit_run() {
  [[ "$ZSH_SUBSHELL" == 0 ]] || return $1
  (( EXIT_BEGUN++ )) && return $1
  exit_ignore_signals
  set +e
  [[ -z "$EXIT_STDERR" ]] || exec >&$EXIT_STDOUT 2>&$EXIT_STDERR
  local rc=$1
  [[ -z "$EXIT_HANDLER" ]] || { "$EXIT_HANDLER" $rc; rc=$?; }
  exit $rc
}
exit_signal() { INTERRUPTED=1; exit_run $1; }
exit_error() { [[ -o errexit ]] && exit_run $1; return 0; }

# For a part that must not stop half way; each command in it needs a bound.
exit_ignore_signals() { trap '' HUP INT TERM PIPE; }
exit_trap_signals() {
  trap 'exit_signal 129' HUP
  trap 'exit_signal 130' INT
  trap 'exit_signal 143' TERM
  trap 'exit_signal 141' PIPE
}

# Without it a subshell, also `$(...)`, stops ignoring the ignored signals. It also
# makes an EXIT trap that a function sets the whole shell's. Set once, here: changed
# in a function, it loses the EXIT trap below.
setopt posix_traps

trap 'exit_run $?' EXIT
trap 'exit_error $?' ZERR
exit_trap_signals

# --- A command in a process group of its own ---------------------------------
#
# Ending only the first process of a build leaves the rest of it running without a
# parent; with a group, group_end ends all of it by the one pid that was saved.
# group_end needs the script's `log`.

GROUP_PID=""

# group_start <cmd...>: in the background as the leader of a group of its own, with
# its pid in GROUP_PID. A background job ignores INT and QUIT, which its own
# children would inherit, a test that sends INT for one; so those are set back.
group_start() {
  GROUP_PREV="${!:-}"; GROUP_PID=starting
  /usr/bin/perl -e 'setpgrp(0, 0) or die "setpgrp: $!"; $SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or die "$ARGV[0]: $!"' "$@" &
  GROUP_PID=$!
}

# A signal can arrive after the job started and before its pid was saved.
# A cleanup calls this first.
group_adopt() {
  [[ "$GROUP_PID" == starting ]] || return 0
  GROUP_PID=""
  [[ -n "${!:-}" && "$!" != "$GROUP_PREV" ]] && GROUP_PID=$!
  return 0
}

# The descendants of $1, one `<pid> <start time>` a line.
exit_descendants() {
  /bin/ps -axo pid=,ppid=,lstart= | /usr/bin/awk -v root="$1" '
    { pid[NR] = $1; parent[NR] = $2; line[NR] = $1 " " $3 " " $4 " " $5 " " $6 " " $7 }
    END { in_tree[root] = 1
      do { more = 0
        for (i = 1; i <= NR; i++) if (!(pid[i] in in_tree) && (parent[i] in in_tree)) { in_tree[pid[i]] = 1; print line[i]; more = 1 }
      } while (more) }'
}

# exit_same_process <pid> <start time>: still that process, not another with its pid.
exit_same_process() { [[ "$(/bin/ps -o lstart= -p "$1" 2>/dev/null | /usr/bin/awk '{ print $1, $2, $3, $4, $5 }')" == "$2" ]]; }

# End every process of the group of group_start, and wait for its descendants
# that made a group of their own, as swift-driver does: TERM, then KILL after
# GROUP_KILL_GRACE_SECS (30). Also right when only the leader has ended.
group_end() {
  [[ -n "$GROUP_PID" ]] || return 0
  local label="${1:-process}" pid="$GROUP_PID" sent=0 deadline=$(( SECONDS + ${GROUP_KILL_GRACE_SECS:-30} )) entry
  local -a tree=("${(@f)$(exit_descendants "$pid")}")
  while kill -0 -- "-$pid" 2>/dev/null || kill -0 "$pid" 2>/dev/null; do
    if (( ! sent )); then
      # Until the job has called setpgrp there is no such group yet.
      if kill -TERM -- "-$pid" 2>/dev/null; then sent=1; else kill -TERM "$pid" 2>/dev/null || true; fi
    elif (( SECONDS >= deadline )); then
      log "$label group $pid still alive after ${GROUP_KILL_GRACE_SECS:-30}s, sending KILL"
      kill -KILL -- "-$pid" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
  wait "$pid" 2>/dev/null || true
  # Those usually end by themselves once the build has gone.
  for entry in "${tree[@]}"; do
    [[ -n "$entry" ]] || continue
    while exit_same_process "${entry%% *}" "${entry#* }"; do
      if (( SECONDS >= deadline )); then
        log "$label left pid ${entry%% *}, sending KILL"
        kill -KILL "${entry%% *}" 2>/dev/null || true
        break
      fi
      sleep 0.1
    done
  done
  GROUP_PID=""
}
