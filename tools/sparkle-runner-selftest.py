#!/usr/bin/env python3
"""sparkle-runner-selftest.py -- an interrupted tools/run-sparkle-update-vm.sh
leaves no build behind, and two runs never share a work folder.

    python3 tools/sparkle-runner-selftest.py

Runs the real runner with --packages-only and a stand-in for its signed build
(BATTY_SPARKLE_STAND_IN_BUILD), in a temporary work folder. Nothing is built,
signed or uploaded, and no VM is used. It signals only the processes that it or
its runners started, by the pids that they wrote down. Needs the SlidingTabs
checkout beside the repo, like the runner. Takes about two minutes.
"""

import fcntl
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
RESULTS = REPO / "build" / "sparkle-tests"
BOUND = 120

# Like the real build: a script whose child goes on when only the script is ended.
# It writes its pids and then waits.
STAND_IN = """#!/bin/zsh
if [[ -e "$SELFTEST/leader-ends" ]]; then
  /bin/sleep 600 &
  print -r -- "$!" > "$SELFTEST/ready"
  exit 3
fi
[[ -e "$SELFTEST/stubborn" ]] && trap '' TERM
if [[ -e "$SELFTEST/own-group" ]]; then
  /usr/bin/perl -e 'setpgrp(0, 0); exec "/bin/sleep", "600"' &
else
  /bin/sleep 600 &
fi
print -r -- "$$ $!" > "$SELFTEST/ready"
wait
/bin/sleep 600
"""

cases = failed = 0


def expect(name, ok, detail=""):
    global cases, failed
    cases += 1
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else ': ' + str(detail)}")


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class Bench:
    def __enter__(self):
        self.dir = Path(tempfile.mkdtemp(prefix="sparkle-runner-selftest."))
        os.mkfifo(self.dir / "ready")
        self.fifo = os.open(self.dir / "ready", os.O_RDWR)
        (self.dir / "build").write_text(STAND_IN)
        (self.dir / "build").chmod(0o755)
        self.runners, self.pids = [], []
        return self

    def __exit__(self, *_):
        for p in self.runners:
            if p.poll() is None:
                p.kill()
                p.wait()
            for d in RESULTS.glob(f"*-{p.pid}"):
                shutil.rmtree(d)
        for pid in self.pids:
            if alive(pid):
                os.kill(pid, signal.SIGKILL)
        os.close(self.fifo)
        shutil.rmtree(self.dir)

    def start(self):
        env = dict(os.environ, SELFTEST=str(self.dir), TMPDIR=str(self.dir), GROUP_KILL_GRACE_SECS="2",
                   BATTY_SPARKLE_STAND_IN_BUILD=str(self.dir / "build"), BATTY_SPARKLE_STAND_IN_WORK=str(self.dir / "work"))
        p = subprocess.Popen([str(REPO / "tools/run-sparkle-update-vm.sh"), "--packages-only"], env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
        self.runners.append(p)
        return p

    def build_pids(self, runner):
        """Wait until the stand-in runs; its pids."""
        if not select.select([self.fifo], [], [], BOUND)[0]:
            runner.kill()
            raise SystemExit("FAIL the stand-in build never started:\n" + runner.communicate()[0])
        pids = [int(x) for x in os.read(self.fifo, 100).split()]
        self.pids += pids
        return pids


def end(runner):
    out = runner.communicate(timeout=BOUND)[0].splitlines()
    return runner.returncode, out


for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    with Bench() as b:
        r = b.start()
        pids = b.build_pids(r)
        r.send_signal(sig)
        rc, out = end(r)
        left = [p for p in pids if alive(p)]
        expect(f"{sig.name}_ends_the_whole_build_before_the_runner", not left and len(pids) == 2, left)
        expect(f"{sig.name}_ends_as_interrupted", rc == 128 + sig and out[-1] == "CHECK SPARKLE: ERROR (interrupted)", (rc, out[-3:]))
        expect(f"{sig.name}_removes_the_throwaway_key", not list(b.dir.glob("sparkle-key.*")))

with Bench() as b:
    (b.dir / "stubborn").touch()
    r = b.start()
    pids = b.build_pids(r)
    r.send_signal(signal.SIGINT)
    rc, out = end(r)
    expect("a_build_that_ignores_TERM_is_killed", rc == 130 and not [p for p in pids if alive(p)] and any("sending KILL" in l for l in out), (rc, out[-4:]))

with Bench() as b:
    (b.dir / "own-group").touch()
    r = b.start()
    pids = b.build_pids(r)
    r.send_signal(signal.SIGINT)
    rc, out = end(r)
    expect("a_child_in_a_group_of_its_own_is_ended", rc == 130 and not [p for p in pids if alive(p)] and any("left pid" in l for l in out), (rc, out[-4:]))

with Bench() as b:
    (b.dir / "leader-ends").touch()
    r = b.start()
    pids = b.build_pids(r)
    rc, out = end(r)
    expect("what_a_failed_build_left_is_ended", rc == 2 and "build A failed (rc=3" in out[-1] and not [p for p in pids if alive(p)], (rc, out[-3:]))

with Bench() as b:
    first = b.start()
    pids = b.build_pids(first)
    sources = b.dir / "work/A/Batty/selftest-marker"
    sources.touch()
    rc, out = end(b.start())
    expect("a_second_run_is_refused", rc == 2 and "another run" in out[-1] and f"runner pid {first.pid}" in out[-1], (rc, out[-3:]))
    expect("the_first_run_goes_on_untouched", sources.exists() and first.poll() is None and all(map(alive, pids)))

    # Nothing can clean up after SIGKILL: the build that is left keeps the lock.
    first.kill()
    first.wait()
    rc, out = end(b.start())
    expect("the_build_of_a_killed_run_keeps_the_lock", all(map(alive, pids)) and rc == 2 and "a build that it left" in out[-1], (rc, out[-3:]))
    for p in pids:
        os.kill(p, signal.SIGKILL)
    # The killed runner's own `sleep 2` has the lock too: wait for the lock itself.
    signal.alarm(BOUND)
    with open(b.dir / "work.lock") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
    signal.alarm(0)
    third = b.start()
    expect("the_lock_is_free_when_that_build_has_ended", len(b.build_pids(third)) == 2)
    third.send_signal(signal.SIGINT)
    end(third)

print(f"{cases} cases, {failed} failed")
sys.exit(1 if failed else 0)
