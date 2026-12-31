#!/usr/bin/env python3
"""exit-selftest.py -- an interrupted script cleans up (#1297): build.sh,
tools/run-ui-tests-vm.sh, tools/run-remote-loop-vm.sh and
tools/run-remote-loop-beta.sh.

    python3 -I tools/exit-selftest.py [self] [build] [ui-vm] [loop-vm] [loop-beta] [--step <n>]
    python3 -I tools/exit-selftest.py --scripts <checkout> ...    # its scripts, not these

Runs copies of the real scripts in a temporary folder with a home of its own and
stand-ins for xcodebuild, tart, tart-lease, tart-golden, and for Batty Beta, its
CLI, Belfry, launchctl, defaults and open. Nothing is built, no VM is used, and no
app, setting or file of the user is touched: run-remote-loop-beta.sh names its
programs by absolute path, so the copy has the stand-ins' paths, and it isn't
started when a real one is left in it.

`loop-beta` runs one scenario, and again one that saves a Project in Batty Beta, and one
whose server is killed and started again on its folder (struck around both restarts). It
interrupts a run, or kills it with SIGKILL and starts the next one, at every 7th call
of a stand-in, or every <n>th. --step 1 takes an hour, the default
twenty minutes. After that everything has to be as it was.

It ends what it started and removes its folders on every way out, also after a
signal, which `self` tests. It signals only processes that it started, by saved
pids: a script's own process group, and what left that group, which is only ever
the stand-ins for a build and `linger`. Those write their pids down first, and end
by themselves when this process or the folder is gone, so SIGKILL leaves the
folder and perhaps a script that waits, but none of those.
"""

import argparse
import json
import os
import plistlib
import queue
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BOUND = 400  # only so that a hang ends; a busy Mac is slow
INTERRUPTS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

cases = failed = 0
counting = threading.Lock()
starting = threading.RLock()  # held to fill a folder or start a script, and to stop that for good
stopping = False
benches = set()


def expect(name, problems):
    global cases, failed
    with counting:
        if stopping:
            return
        cases += 1
        failed += bool(problems)
        print(f"FAIL {name}: {problems}" if problems else f"ok   {name}", flush=True)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def kill(pids):
    for pid in pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def ps(columns, *which):
    return subprocess.run(["/bin/ps", *which, "-wwo", columns], capture_output=True, text=True, errors="replace").stdout.splitlines()


# What outlives the script that started it: a build, an app, a server, a VM.
LINGER = """#!/usr/bin/perl
open(my $pids, ">>", "@DIR@/pids") or exit 1;
syswrite $pids, "$$\\n";
close $pids;
while (kill(0, @SELFTEST@) && -e "@DIR@/pids") { select undef, undef, undef, 0.5 }
"""


def held(fill):
    def run(*args):
        with starting:
            return fill(*args)
    return run


class Bench:
    """A folder with a copy of the scripts, stand-ins first in PATH, and a home."""

    def __init__(self, scripts):
        with starting:
            if stopping:
                sys.exit()  # ends this thread
            self.dir = Path(tempfile.mkdtemp(prefix="exit-selftest.")).resolve()
            self.started, self.over = [], set()
            benches.add(self)
            self.fill(scripts)

    def fill(self, scripts):
        self.repo, self.bin, self.home, self.tmp = (self.dir / n for n in ("Batty", "bin", "home", "tmp"))
        for d in (self.bin, self.home, self.tmp, self.repo / "tools", self.repo / "scripts", self.repo / "Configuration"):
            d.mkdir(parents=True)
        shutil.copy2(scripts / "build.sh", self.repo)
        shutil.copy2(scripts / "scripts/set-environment.sh", self.repo / "scripts")
        for f in (scripts / "tools").glob("*"):
            if f.suffix in (".sh", ".zsh", ".py", ".txt"):
                shutil.copy2(f, self.repo / "tools")
        (self.dir / "pids").touch()
        self.stand_in("linger", LINGER)
        os.mkfifo(self.dir / "ready")
        self.fifo = os.open(self.dir / "ready", os.O_RDWR)

    def __enter__(self):
        return self

    def lingering(self):
        """The saved pids that are still a stand-in's, not another process's."""
        try:
            pids = (self.dir / "pids").read_text().split()
        except FileNotFoundError:
            return []
        rows = [line.split(None, 2) for line in ps("pid=,stat=,command=", "-p", ",".join(pids))] if pids else []
        return [int(row[0]) for row in rows if len(row) == 3 and not row[1].startswith("Z") and f"{self.dir}/bin/" in row[2]]

    def clean(self):
        """End what this one started and remove its folder. Can run beside the
        thread that uses it, so it waits for no child of this process."""
        until = time.monotonic() + 60
        for p in self.started:
            if p in self.over:
                continue
            while (group := self.group(p, "pid")) and time.monotonic() < until:
                kill(group)
                time.sleep(0.05)
            # From here on its number can be another group's.
            self.over.add(p)
        while self.dir.exists() and time.monotonic() < until:
            kill(self.lingering())
            shutil.rmtree(self.dir, ignore_errors=True)
        if self.dir.exists():
            print(f"FAIL {self.dir} can't be removed", flush=True)
        benches.discard(self)

    def __exit__(self, *_):
        self.clean()
        for p in self.started:
            p.wait()
            if p.stdout:
                p.stdout.close()
        os.close(self.fifo)

    def stand_in(self, name, text, folder=None):
        path = (folder or self.bin) / name
        path.write_text(text.replace("@DIR@", str(self.dir)).replace("@SELFTEST@", str(os.getpid())))
        path.chmod(0o755)

    def start(self, *command, **env):
        env = {"HOME": str(self.home), "TMPDIR": str(self.tmp), "USER": "selftest", "LANG": "en_US.UTF-8",
               "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "BATTY_CHECK_SUMMARY": "0",
               "MEMORY_COORDINATION_DIR": str(self.dir / "memory"), **env}
        with starting:
            if stopping:
                sys.exit()
            p = subprocess.Popen([str(self.repo / command[0]), *command[1:]], env=env, text=True, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
            self.started.append(p)
        return p

    def heard(self):
        """The next line that a stand-in writes to the pipe."""
        if not select.select([self.fifo], [], [], BOUND)[0]:
            print(f"no stand-in was reached in {BOUND} s", flush=True)
            return []
        line = b""
        while not line.endswith(b"\n"):
            line += os.read(self.fifo, 1)
        return line.decode().split()

    def group(self, p, what="command"):
        """The processes of a script's own process group that still run."""
        rows = [line.split(None, 3) for line in ps("pgid=,pid=,stat=,command=", "-ax")]
        return [int(row[1]) if what == "pid" else row[3] for row in rows if int(row[0]) == p.pid and not row[2].startswith("Z")]

    def end(self, p):
        try:
            out = p.communicate(timeout=BOUND)[0]
        except subprocess.TimeoutExpired:
            kill(self.group(p, "pid"))
            return None, [f"didn't end in {BOUND} s"]
        return p.returncode, out.splitlines() or ["no output"]


def interrupt(p, how):
    """Ctrl-C and a closed terminal reach the whole group; TERM only the script."""
    if how == signal.SIGTERM:
        p.send_signal(how)
    else:
        os.killpg(p.pid, how)


# --- build.sh ------------------------------------------------------------------------

XCODEBUILD = """#!/bin/zsh -f
if [[ -e @DIR@/passes || ( -e @DIR@/builds && "$1" == build-for-testing ) ]]; then
  print -r -- "$(/usr/bin/python3 -I -c 'import signal; print(signal.getsignal(signal.SIGINT) is signal.default_int_handler)')" > @DIR@/int-is-default
  print "** BUILD SUCCEEDED **"; exit 0
fi
print $$ >> @DIR@/pids
[[ -e @DIR@/stubborn ]] && trap 'print TERM > @DIR@/ready' TERM && trap '' INT HUP
@DIR@/bin/linger &
print "$$ $!" > @DIR@/ready
while [[ -e @DIR@/pids ]] && kill -0 @SELFTEST@; do wait; /bin/sleep 0.2; done
"""


# The real one reads the schemes and the tests, which aren't copied.
UNIT_TARGETS = """import sys
if "NoSuchTests" in sys.argv:
    print("no suite named NoSuchTests")
    sys.exit(2)
print("scheme=BattyKit Unit Tests" if len(sys.argv) == 1 else "scheme=OneTests")
print("targets=OneTests,TwoTests" if len(sys.argv) == 1 else "targets=OneTests")
for f in sys.argv[1:]:
    print(f"only=OneTests/{f}")
"""


def build(scripts):
    def bench(active="Prod"):
        b = Bench(scripts)
        for variant in ("Beta", "Prod"):
            (b.repo / f"Configuration/{variant}.xcconfig").write_text("")
        b.active = b.repo / "Configuration/Active.xcconfig"
        b.before = f'#include "{active}.xcconfig"\n// as found\n' if active else None
        if active:
            b.active.write_text(b.before)
        b.stand_in("xcodebuild", XCODEBUILD)
        (b.repo / "tools/unit-targets.py").write_text(UNIT_TARGETS)
        disk(b, 500)
        return b

    def disk(b, gb):
        """The free space that build.sh sees."""
        kb = gb * 1_000_000_000 // 1024 + 1
        b.stand_in("df", f"#!/bin/sh\necho Filesystem 1024-blocks Used Available Capacity Mounted\necho /dev/disk0 1 1 {kb} 1% /\n")

    def wrong(b, p, pids=()):
        now = b.active.read_text() if b.active.exists() else None
        return [w for w in (now != b.before and f"Active.xcconfig is {now!r}", [p for p in pids if alive(p)] and "the build still runs",
                            list(b.tmp.iterdir()) and "a backup is left") if w]

    for action in (["build"], ["build", "--verbose"], ["unit"], ["release"], ["archive"]):
        for how in INTERRUPTS:
            with bench() as b:
                p = b.start("build.sh", *action)
                pids = [int(x) for x in b.heard()]
                during = b.active.read_text()
                interrupt(p, how)
                rc, out = b.end(p)
                problems = wrong(b, p, pids)
                if rc != 128 + how:
                    problems.append(f"exit {rc}")
                if action[0] in ("build", "unit") and out[-1] != f"CHECK {action[0].upper()}: ERROR (interrupted)":
                    problems.append(out[-3:])
                if during == b.before and action[0] != "release":
                    problems.append("Beta wasn't selected")
                expect(f"build.sh {' '.join(action)}, {how.name}", problems)
    for how in INTERRUPTS:
        with bench() as b:
            (b.dir / "builds").touch()
            p = b.start("build.sh", "unit", BATTY_UNIT_PROCESSES="2")
            pids = [int(x) for _ in range(2) for x in b.heard()]
            interrupt(p, how)
            rc, out = b.end(p)
            problems = wrong(b, p, pids) + ([] if rc == 128 + how else [f"exit {rc}"]) + ([] if len(pids) == 4 else [pids])
            if out[-1] != "CHECK UNIT: ERROR (interrupted)":
                problems.append(out[-3:])
            expect(f"build.sh unit, two test processes, {how.name}", problems)
    with bench(active=None) as b:
        p = b.start("build.sh")
        pids = [int(x) for x in b.heard()]
        interrupt(p, signal.SIGINT)
        b.end(p)
        expect("build.sh, no Active.xcconfig before", wrong(b, p, pids))
    with bench() as b:
        (b.dir / "stubborn").touch()
        p = b.start("build.sh", GROUP_KILL_GRACE_SECS="2")
        pids = [int(x) for x in b.heard()]
        interrupt(p, signal.SIGINT)
        b.heard()  # the build was told to end, so the cleanup is half way
        interrupt(p, signal.SIGINT)
        rc, out = b.end(p)
        expect("build.sh, a second Ctrl-C, and a build that ignores TERM", wrong(b, p, pids) + ([] if rc == 130 else [f"exit {rc}"]))
    with bench() as b:
        p = b.start("build.sh")
        pids = [int(x) for x in b.heard()]
        p.stdout.close()  # `./build.sh | tee log`: Ctrl-C ended tee first
        interrupt(p, signal.SIGINT)
        p.wait(BOUND)
        p.stdout = None
        expect("build.sh, nobody reads its output any more", wrong(b, p, pids))
    with bench() as b:
        p = b.start("build.sh")
        pids = [int(x) for x in b.heard()]
        b.before = '#include "Prod.xcconfig"\n'  # somebody selects a variant meanwhile
        b.active.write_text(b.before)
        interrupt(p, signal.SIGINT)
        b.end(p)
        expect("build.sh, Active.xcconfig changed meanwhile", wrong(b, p, pids))
    for action in (["build"], ["build", "--verbose"], ["archive"]):
        with bench() as b:
            (b.dir / "passes").touch()
            p = b.start("build.sh", *action)
            rc, out = b.end(p)
            problems = wrong(b, p) + ([] if rc == 0 else [f"exit {rc}"])
            if (b.dir / "int-is-default").read_text() != "True\n":
                problems.append("the build ignores SIGINT")
            if action[0] == "build" and not out[-1].startswith("CHECK BUILD: PASSED"):
                problems.append(out[-3:])
            if "--verbose" in action and "** BUILD SUCCEEDED **" not in next((b.repo / "build/checks").glob("*.log")).read_text():
                problems.append("the log isn't complete")
            expect(f"build.sh {' '.join(action)}, passed", problems)
    for action, gb, limit, error in (
            (["build"], 14, None, "only 14 GB free on the disk; "), (["unit"], 14, None, "only 14 GB free on the disk; "),
            (["build"], 15, None, None), (["unit"], 15, None, None),
            (["build"], 14, "10", None), (["build"], 40, "50", "only 40 GB free on the disk; "), (["build"], 0, "0", None),
            (["unit"], 500, "1.5", "BATTY_MIN_FREE_GB must be ")):
        with bench() as b:
            disk(b, gb)
            (b.dir / "passes").touch()
            rc, out = b.end(b.start("build.sh", *action, **({"BATTY_MIN_FREE_GB": limit} if limit else {})))
            problems = wrong(b, None)
            if (b.dir / "int-is-default").exists() == bool(error):
                problems.append("xcodebuild was started" if error else "xcodebuild wasn't started")
            if error and (rc != 2 or not out[-1].startswith(f"CHECK {action[0].upper()}: ERROR ({error}")):
                problems.append((rc, out[-3:]))
            if not error and action == ["build"] and rc != 0:
                problems.append((rc, out[-3:]))
            expect(f"build.sh {action[0]}, {gb} GB free, limit {limit or 'as it is'}", problems)
    for filters, scheme, only in (([], "BattyKit Unit Tests", []), (["ATests", "BTests/two words()"], "OneTests",
                                  ["-only-testing:OneTests/ATests", "-only-testing:OneTests/BTests/two words()"]),
                                  (["ATests", "NoSuchTests"], None, None)):
        with bench() as b:
            b.stand_in("xcodebuild", '#!/bin/zsh -f\nprint -rl -- "$@" > @DIR@/called\nprint "✔ Test run with 3 tests passed after 1 seconds."\n')
            rc, out = b.end(b.start("build.sh", "unit", "--full", *filters, **({} if filters else {"BATTY_UNIT_PROCESSES": "1"})))
            called = (b.dir / "called").read_text().splitlines() if (b.dir / "called").exists() else None
            problems = wrong(b, None)
            if scheme is None:
                want = (2, "CHECK UNIT: ERROR (no suite named NoSuchTests)")
                problems += ["xcodebuild was started"] if called else []
            else:
                # One process ran, so a run without a filter misses a target.
                want = (0, "CHECK UNIT: PASSED (3 tests)") if only else (2, "CHECK UNIT: ERROR (1 of 2 test targets ran)")
                if not called or called[called.index("-scheme") + 1] != scheme or [a for a in called if a.startswith("-only-testing")] != only:
                    problems.append(called)
            if (rc, out[-1]) != want:
                problems.append((rc, out[-3:]))
            expect(f"build.sh unit --full {' '.join(filters)}".rstrip(), problems)
    for processes, starts, last in (
            ("2", ["build-for-testing", "test-without-building -only-testing:OneTests", "test-without-building -skip-testing:OneTests"],
             (0, "CHECK UNIT: PASSED (6 tests)")),
            ("0", [], (2, "CHECK UNIT: ERROR (BATTY_UNIT_PROCESSES must be a whole number, 1 or more)"))):
        with bench() as b:
            b.stand_in("xcodebuild", '''#!/bin/zsh -f
print -r -- "$1" ${(M)@:#*-testing:*} >> @DIR@/called
[[ "$1" == build-for-testing ]] && exit 0
/bin/mkdir "${@[-1]}"
print "✔ Test run with 3 tests passed after 1 seconds."
''')
            # Merges, and can read nothing, so the log is counted.
            b.stand_in("xcrun", '#!/bin/zsh -f\n[[ "$2" == merge ]] && exec /bin/mkdir "${@[-1]}"\nexit 1\n')
            rc, out = b.end(b.start("build.sh", "unit", BATTY_UNIT_PROCESSES=processes))
            called = (b.dir / "called").read_text().splitlines() if (b.dir / "called").exists() else []
            problems = wrong(b, None) + ([] if sorted(called) == starts else [called]) + ([] if (rc, out[-1]) == last else [(rc, out[-3:])])
            expect(f"build.sh unit, BATTY_UNIT_PROCESSES={processes}", problems)
    for action in (["terminate"], ["clean", "terminate"]):
        with bench() as b:
            for name in ("pkill", "killall", "pgrep", "osascript", "xcodebuild"):
                b.stand_in(name, '#!/bin/zsh -f\nprint -r -- "${0:t} $*" >> @DIR@/called\n')
            before = b.active.stat().st_mtime_ns
            rc, out = b.end(b.start("build.sh", *action))
            called = b.dir / "called"
            problems = wrong(b, None) + ([] if rc == 2 else [f"exit {rc}"])
            if called.exists():
                problems.append(f"called {called.read_text()!r}")
            if b.active.stat().st_mtime_ns != before:
                problems.append("Active.xcconfig was written")
            if len(out) != 1 or "Cmd-Q" not in out[0]:
                problems.append(out)
            expect(f"build.sh {' '.join(action)}, which was removed, ends nothing", problems)


# --- The VM runners --------------------------------------------------------------------

GOLDEN = "batty-selftest-golden"
TART = """#!/bin/zsh -f
print -r -- "$*" >> @DIR@/tart.log
hang() { print "$$" > @DIR@/ready; exec @DIR@/bin/linger; }
case "$1" in
  list) print "local GOLDEN 1 1 stopped"; for c in @DIR@/clones/*(N); do print "local ${c:t} 1 1 stopped"; done ;;
  clone) : > "@DIR@/clones/$3" ;;
  run) exec @DIR@/bin/linger ;;
  exec)
    [[ "$*" == *kern.hv_vmm_present* ]] && { print 1; exit 0; }
    [[ "$*" == *"$(<@DIR@/hang-at)"* ]] && hang ;;
  stop)
    [[ -e @DIR@/slow-stop ]] || exit 0
    print stopping > @DIR@/ready
    read -r go < @DIR@/go ;;
  delete) /bin/rm "@DIR@/clones/$2" ;;
esac
exit 0
""".replace("GOLDEN", GOLDEN)
VM_STAND_INS = {
    "tart": TART,
    "tart-golden": f"#!/bin/zsh -f\nprint {GOLDEN}\n",
    "tart-lease": """#!/bin/zsh -f
[[ "$1" == release ]] && { /bin/rm @DIR@/lease; exit 0; }
[[ -e @DIR@/no-lease ]] && exit 4
[[ "$(<@DIR@/hang-at)" == tart-lease ]] && { print "$$" > @DIR@/ready; exec /bin/sleep 5; }
: > @DIR@/lease; print lease-1
""",
    "sysctl": "#!/bin/zsh -f\nprint 16384\n",
    "vm_stat": "#!/bin/zsh -f\nprint 'Pages free: 9000000.\nPages inactive: 1.\nPages purgeable: 1.'\n",
    "df": "#!/bin/zsh -f\nprint 'x\n/dev/x 1 1 900000000'\n",
    "getconf": "#!/bin/zsh -f\nprint -r -- @DIR@/tmp/\n",
}


def vm(scripts, script, stage, args, points):
    def bench(hang_at="nothing"):
        with starting:
            b = Bench(scripts)
            for name, text in VM_STAND_INS.items():
                b.stand_in(name, text)
            (b.dir / "clones").mkdir()
            (b.dir / "hang-at").write_text(hang_at)
            os.mkfifo(b.dir / "go")
            tests = b.repo / "BattyUITests"
            tests.mkdir()
            (tests / "OneTests.swift").write_text("import XCTest\nfinal class OneTests: XCTestCase {\n    func testOne() {}\n}\n")
            (b.dir / "SlidingTabs").mkdir()
            (b.dir / "SlidingTabs/file").write_text("")
            for repo in (b.repo, b.dir / "SlidingTabs"):
                for command in (["init", "-q"], ["add", "."], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "x"]):
                    subprocess.run(["/usr/bin/git", "-C", str(repo), *command], check=True, env={"HOME": str(b.home), "PATH": "/usr/bin:/bin"})
            return b

    def wrong(b, p):
        log = (b.dir / "tart.log").read_text().splitlines()
        gone = [line.split()[0] for line in log if line.startswith(("stop ", "delete "))]
        return [w for w in (list((b.dir / "clones").iterdir()) and "the VM is left", (b.dir / "lease").exists() and "the lease is left",
                            [f.name for f in b.tmp.iterdir()], b.group(p), gone.count("delete") > 1 and "cleaned up twice") if w]

    for at in [*points, "tart-lease"]:
        for how in INTERRUPTS:
            with bench(at) as b:
                p = b.start(script, *args)
                b.heard()
                interrupt(p, how)
                rc, out = b.end(p)
                problems = wrong(b, p)
                if rc != 128 + how or out[-1] != f"CHECK {stage}: ERROR (interrupted)":
                    problems.append((rc, out[-2:]))
                expect(f"{script}, {how.name} at '{at}'", problems)
    with bench(points[0]) as b:
        (b.dir / "slow-stop").touch()
        p = b.start(script, *args)
        b.heard()
        interrupt(p, signal.SIGINT)
        b.heard()  # `tart stop` runs
        interrupt(p, signal.SIGINT)
        (b.dir / "slow-stop").unlink()
        with open(b.dir / "go", "w") as go:
            go.write("go\n")
        rc, out = b.end(p)
        expect(f"{script}, a second Ctrl-C while the VM stops", wrong(b, p) + ([] if rc == 130 else [f"exit {rc}"]))
    with bench(points[0]) as b:
        p = b.start(script, *args)
        b.heard()
        p.stdout.close()
        interrupt(p, signal.SIGINT)
        p.wait(BOUND)
        p.stdout = None
        expect(f"{script}, nobody reads its output any more", wrong(b, p))
    with bench() as b:
        (b.dir / "no-lease").touch()
        rc, out = b.end(b.start(script, *args))
        problems = [f.name for f in b.tmp.iterdir()]
        if rc != 2 or not out[-1].startswith(f"CHECK {stage}: ERROR ("):
            problems.append((rc, out[-2:]))
        expect(f"{script}, no lease", problems)


# --- run-remote-loop-beta.sh -------------------------------------------------------------

# Every stand-in counts its call. At the call that @DIR@/strike-at names, the runner
# gets the signal, or its whole group as from Ctrl-C.
BETA_COUNT = """#!/usr/bin/python3 -I
import fcntl, json, os, plistlib, signal, subprocess, sys, time
D = "@DIR@"
me, args = os.path.basename(sys.argv[0]), sys.argv[1:]
lock = open(D + "/count", "r+")
fcntl.flock(lock, fcntl.LOCK_EX)
calls = lock.read().splitlines()
lock.write(" ".join([me, *args])[:150].replace("\\n", " ") + "\\n")
lock.flush()
def strike():
    try: at, name, runner = open(D + "/strike-at").read().split()
    except (OSError, ValueError): return
    if len(calls) + 1 != int(at): return
    os.unlink(D + "/strike-at")
    # This stand-in goes on: what a real one began goes on too.
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    if name == "SIGINT": os.killpg(int(runner), signal.SIGINT)
    else: os.kill(int(runner), getattr(signal, name))
strike()
fcntl.flock(lock, fcntl.LOCK_UN)
def state(name, new=None):
    path = f"{D}/state/{name}"
    if new is not None:
        with open(path + f".{os.getpid()}", "w") as f: f.write(json.dumps(new))
        os.rename(path + f".{os.getpid()}", path)
        return new
    try: return json.load(open(path))
    except OSError: return None
def app():
    pid = state("app-pid")
    try: os.kill(pid or -1 << 40, 0)
    except (OSError, OverflowError): return None
    return pid
"""
BETA_STAND_INS = {
    "open": """
if not app():
    # launchd starts an app, so it doesn't ignore what the runner ignores.
    for one in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM): signal.signal(one, signal.SIG_IGN if os.path.exists(D + "/app-stays") else signal.SIG_DFL)
    state("app-pid", subprocess.Popen([D + "/bin/linger"], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, close_fds=True).pid)
""",
    "pgrep": """
if args[0] == "-ax":
    print(app() or "", end="")
elif args[0] == "-P":
    os.execv("/usr/bin/pgrep", ["pgrep", *args])
""",
    "ps": """
if args[:2] == ["-wwo", "comm="] and args[3:] == [str(app())]:
    print(D + "/Applications/Batty Beta.app/Contents/MacOS/Batty Beta")
elif args == ["-axwwo", "pid=,ppid=,command="]:
    # Other runs of this self-test aren't a killed run of this one.
    print(*[line for line in subprocess.check_output(["/bin/ps", *args], text=True, errors="replace").splitlines() if D in line], sep="\\n")
else:
    os.execv("/bin/ps", ["ps", *args])
""",
    "defaults": """
kept = state("defaults")
if args[0] == "export": sys.stdout.buffer.write(plistlib.dumps(kept))
elif args[0] == "import": state("defaults", {**kept, **plistlib.loads(sys.stdin.buffer.read())})
elif args[0] == "delete": del kept[args[2]]; state("defaults", kept)
elif args[0] == "write": state("defaults", {**kept, args[2]: args[4] == "YES"})
elif args[2] in kept: print(int(kept[args[2]]))
else: sys.exit(1)
""",
    "launchctl": """
job = state("job")
if args[0] == "bootstrap": state("job", {"path": args[2]})
elif args[1].endswith(".host") or not job: sys.exit(113)
elif args[0] == "print": print("\\tpath = " + job["path"])
else: os.unlink(D + "/state/job")
""",
    "log": """
print("the app's log", flush=True)
os.execv(D + "/bin/linger", ["linger"])
""",
    "codesign": """
print("TeamIdentifier=XV8BAAVZ6V", file=sys.stderr)
""",
    "mv": """
os.execv("/bin/mv", ["mv", *args])
""",
    "rm": """
os.execv("/bin/rm", ["rm", *args])
""",
}
BETA_CLI = """
def projects(new=None):
    path = D + "/home/Library/Application Support/Batty Beta/projects.json"
    if new is None: return json.load(open(path))
    with open(path + ".part", "w") as f: f.write(json.dumps(new, indent=2))
    os.rename(path + ".part", path)
if not app(): sys.exit(3)
verb = " ".join(args[:2])
tabs = state("tabs")
if verb == "tab close":
    state("tabs", [t for t in tabs if t["id"] != args[3]])
elif args[0] == "list":
    sessions = {}
    for t in tabs: sessions.setdefault(t.get("session", "first"), []).append(t)
    print(json.dumps({"windows": [{"selectedSessionID": "first", "sessions": [{"id": s, "path": "/x", "root": {"tabs": inside}} for s, inside in sessions.items()]}]}))
elif verb == "project create":
    # The app writes all Projects again, in its own format.
    saved = projects()
    saved["projects"].append({"id": f"P-{len(calls)}", "name": args[3], "rootPath": args[5]})
    projects(saved)
    print(json.dumps({"id": f"P-{len(calls)}", "created": True}))
elif verb == "project open":
    saved = projects()
    project = next(p for p in saved["projects"] if p["name"] == args[2])
    project["lastOpenedAt"] = str(len(calls))
    projects(saved)
    pid, session = project["id"].lower(), "session-" + project["id"]
    created = not any(t.get("session") == session for t in tabs)
    if created and "--server" not in args:
        state("tabs", tabs + [{"id": f"tab-{len(calls)}-{n}", "title": str(n), "session": session} for n in range(3)])
    elif created:
        run = state("run") or state("run", {"id": "run", "project": pid, "terminals": [f"term-{len(calls)}-{n}" for n in range(3)]})
        state("tabs", tabs + [{"id": f"tab-{one}", "title": one, "term": one, "session": session, "project": pid} for one in run["terminals"]])
    print(json.dumps({"name": args[2], "sessionID": session, "created": created}))
elif verb == "project list":
    print(json.dumps(projects()))
elif verb == "session close":
    state("tabs", [t for t in tabs if t.get("session") != args[3]])
    print(json.dumps({"sessionID": args[3]}))
elif verb == "remote servers":
    print(json.dumps({"servers": [{"pin": "PIN"}]}))
elif verb == "remote list":
    # A server that has gone gives an error and no terminals.
    try: os.kill(state("pinned") or -1 << 40, 0)
    except (OSError, OverflowError): tabs = []
    print(json.dumps({"terminals": [{"id": t["term"], "openTabID": t["id"], "controlledHere": True, "state": "running", "labels": {"batty.project": t.get("project")}} for t in tabs if "term" in t]}))
elif verb == "remote open":
    folder = args[-1]
    state("tabs", tabs + [{"id": f"remote-{len(calls)}", "title": "loop-ready", "term": f"term-{len(calls)}"}])
    os.mkdir(folder + "/out")
    for n in range(1, 20): open(f"{folder}/out/{n}.json", "w").write("{}")
    open(folder + "/info.json", "w").write("{}")
    open(folder + "/starts", "w").write("1")
    print(json.dumps({"terminalID": f"term-{len(calls)}", "tabID": f"remote-{len(calls)}"}))
elif verb == "pane output":
    print(json.dumps({"lines": [f"loop-{n}" for n in range(1, 30)]}))
os.makedirs(D + "/home/Library/Application Support/Batty Beta", exist_ok=True)
with open(f"{D}/home/Library/Application Support/Batty Beta/terminal-layout.json", "w") as f: f.write(json.dumps({"windowsWithRemote": [{"tabs": [
    {"id": t["id"], **({"remote": {"serverPin": "PIN"}} if "term" in t else {})} for t in state("tabs")]}]}))
"""
# Its folder goes with a normal stop, and stays when it is killed.
SERVES = """#!/usr/bin/perl
use POSIX ();
$SIG{TERM} = sub { system("/bin/rm", "-rf", "@DIR@/tmp/belfry-test-x"); exit 0 };
open(my $pids, ">>", "@DIR@/pids") or exit 1;
syswrite $pids, "$$\\n";
close $pids;
POSIX::sigprocmask(POSIX::SIG_UNBLOCK(), POSIX::SigSet->new(POSIX::SIGTERM()));
while (kill(0, @SELFTEST@) && -e "@DIR@/pids") { select undef, undef, undef, 0.2 }
"""
BELFRY = """
if args[0] == "test-server":
    import glob
    home, again = D + "/tmp/belfry-test-x", args[2] == "--restart"
    if again and (args[3] != home or not os.path.exists(home + "/test-server.json")): sys.exit("belfry-host-beta test-server: can't restart")
    if again and os.path.exists(D + "/port-taken"): sys.exit("belfry-host-beta test-server: the port is taken")
    if again and os.path.exists(D + "/restart-hangs"): time.sleep(60)
    # From here on it ends as the real one does, and takes its folder with it.
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
    if not again:
        os.makedirs(home, mode=0o700)
        open(home + "/test-server.json", "w").write(args[3])
    restarts = state("restarts", (state("restarts") or 0) + 1 if again else 0)
    if again:
        # What Batty Beta finds out by itself.
        for log in glob.glob(D + "/Batty/build/remote-loop/beta-*/server/stream.log"):
            open(log, "a").write("".join(f"x terminal {t['term']} stopped: gone\\n" for t in state("tabs") if "term" in t))
    # The gateway writes these when it knows a server.
    G = D + "/home/Library/Application Support/co.sstools.Batty.beta/Belfry/"
    open(G + "paired-server-addresses.json", "w").write("the run's")
    open(G + "shared-store-import.json", "w").write("the run's")
    can = {} if os.path.exists(D + "/old-belfry") else {"capabilities": ["testServer.handoff", "testServer.restart"]}
    print(json.dumps({**can, "restarts": restarts, "lastStart": "restart" if again else "start", "keepsHome": False, "variant": "beta", "instance": open(home + "/test-server.json").read(), "port": 47999, "address": "127.0.0.1:47999", "home": D + "/tmp/belfry-test-x",
                      "socket": D + "/tmp/belfry-test-x/s", "pid": os.getpid(), "pin": "PIN", "pairingCode": "CODE"}), flush=True)
    open(D + "/state/pinned", "w").write(str(os.getpid()))
    os.execv(D + "/bin/serves", ["serves", *args])
run = state("run")
if run and args[:2] == ["project", "status"]:
    shown = any(t.get("project") for t in state("tabs"))
    print(json.dumps({"id": "run", "state": "running", "slots": [{"terminal": t, "state": "running"} for t in run["terminals"]], "connected": [{}] if shown else []}))
elif run and args[0] == "list":
    print(json.dumps([{"id": t, "labels": {"batty.project": run["project"], "batty.start": "s"}, "state": {"running": {}}} for t in run["terminals"]]))
elif args[0] == "list":
    print("[]")
elif args[:2] == ["project", "end"]:
    state("run", False)
    print("{}")
else:
    print("{}")
"""
REAL_PROGRAMS = ["/usr/bin/open", "/usr/bin/pgrep", "/bin/ps", "/usr/bin/defaults", "/bin/launchctl", "/usr/bin/log", "/usr/bin/codesign", "/bin/mv", "/bin/rm"]


@held
def beta_bench(scripts, running):
    b = Bench(scripts)
    os.close(b.fifo)
    b.fifo = os.open("/dev/null", os.O_RDONLY)
    for name, text in {**BETA_STAND_INS, "belfry-beta": BELFRY}.items():
        b.stand_in(name, BETA_COUNT + text)
    b.stand_in("serves", SERVES)
    b.stand_in("remote-loop-belfry.sh", f"#!/bin/zsh -f\nprint -r -- {b.dir}/bin\n", b.repo / "tools")
    for f in ("run-remote-loop-beta.sh", "remote-loop-scenarios.zsh", "remote-loop-helper.py", "exit-lib.zsh"):
        path = b.repo / "tools" / f
        if not path.exists():
            continue  # a checkout from before exit-lib.zsh
        text = path.read_text()
        for real in REAL_PROGRAMS:
            text = re.sub(rf"(?<![\w/]){real}(?![\w])", str(b.bin / Path(real).name), text)
        text = text.replace("/usr/bin/getconf DARWIN_USER_TEMP_DIR", f"/bin/echo {b.tmp}/").replace('"/Applications/', f'"{b.dir}/Applications/')
        left = [r for r in [*REAL_PROGRAMS, "getconf", '"/Applications', "osascript", "/usr/bin/kill"] if re.search(rf"(?<![\w/]){re.escape(r)}(?![\w])", text)]
        if left:
            sys.exit(f"FAIL {f} would use the real {left}: add a stand-in")
        path.write_text(text)
    for app, version in ((b.dir / "Applications/Batty Beta.app", "1.0"), (b.dir / "new/Batty Beta.app", "2.0")):
        (app / "Contents/Resources/bin").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "co.sstools.Batty.beta", "CFBundleShortVersionString": version, "CFBundleVersion": "1"}))
        b.stand_in("batty", BETA_COUNT + BETA_CLI, app / "Contents/Resources/bin")
    gateway = b.home / "Library/Application Support/co.sstools.Batty.beta/Belfry"
    gateway.mkdir(parents=True)
    (gateway / "shared-store-import.json").write_text("the user's")
    saved = b.home / "Library/Application Support/Batty Beta"
    saved.mkdir()
    # Not as the app writes it, so that only the same bytes are the same.
    (saved / "projects.json").write_text('{ "version":1,"projects":[ {"name":"Batty",  "id":"U1","approvedCommandsHash":"approved"} ]}\n')
    b.state = b.dir / "state"
    b.state.mkdir()
    (b.dir / "count").write_text("")
    (b.state / "defaults").write_text(json.dumps({"co.sstools.Batty.remoteTerminalsEnabled": False, "co.sstools.Batty.other": True}))
    (b.state / "tabs").write_text(json.dumps([{"id": "the-users", "title": "x"}]))
    if running:
        subprocess.run([str(b.bin / "open")], check=True)
        (b.dir / "count").write_text("")
    b.app_pid = lambda: next((p for p in [int((b.state / "app-pid").read_text())] if alive(p)), None) if (b.state / "app-pid").exists() else None
    return b


def beta_state(b):
    gateway = b.home / "Library/Application Support/co.sstools.Batty.beta/Belfry"
    return {
        "settings": json.loads((b.state / "defaults").read_text()),
        "gateway files": {f.name: f.read_text() for f in gateway.iterdir()},
        "gateway job": (b.state / "job").exists(),
        "Projects": (b.home / "Library/Application Support/Batty Beta/projects.json").read_text(),
        "app runs": b.app_pid() is not None,
        "Tabs": [t["id"] for t in json.loads((b.state / "tabs").read_text())],
        "left in the temporary folder": sorted(f.name for f in b.tmp.iterdir()),
        "app": (b.dir / "Applications/Batty Beta.app").exists(),
    }


def beta_run(b, args, strike=None):
    """One run, struck at a call. Its status, last line, and whether it was struck."""
    if strike:
        # The runner's pid is known only after the start, so it is held until then.
        os.mkfifo(b.dir / "hold")
        script = b.repo / "tools/held.sh"
        script.write_text(f'#!/bin/zsh -f\nread -r go < {b.dir}/hold\nexec {b.repo}/tools/run-remote-loop-beta.sh "$@"\n')
        script.chmod(0o755)
        p = b.start("tools/held.sh", *args)
        (b.dir / "strike-at").write_text(f"{strike[0]} {strike[1].name} {p.pid}")
        with open(b.dir / "hold", "w") as hold:
            hold.write("go\n")
    else:
        p = b.start("tools/run-remote-loop-beta.sh", *args)
    # What a killed run left has its output too, so this doesn't wait for its end.
    lines = []
    reader = threading.Thread(target=lambda: lines.extend(p.stdout), daemon=True)
    reader.start()
    try:
        p.wait(BOUND)
    except subprocess.TimeoutExpired:
        lines.append(f"didn't end in {BOUND} s")
        p.kill()
        p.wait()
    if not strike or strike[1] != signal.SIGKILL:
        # Batty Beta's helpers end within a second of the run that started them.
        until = time.monotonic() + 30
        while b.group(p) and time.monotonic() < until:
            time.sleep(0.2)
        reader.join(BOUND)
    return p, [line.rstrip("\n") for line in list(lines)] or ["no output"]


def loop_beta(scripts, step):
    def named(args):
        return "".join(text for one, text in (("--app", ", --app"), ("project-start", ", a Project"), ("server-restart", ", a server that restarts")) if one in args)

    restarts, plain, projects = ["--scenario", "server-restart"], ["--scenario", "create"], ["--with-projects-in-batty-beta", "--scenario", "project-start"]
    jobs = []
    for args, wanted in ((projects[1:], "refusing: project-start saves a Project"), (["--scenario", "create,project-dropped"], "refusing: project-dropped saves a Project"),
                         (["--full", "--abort", "project-start"], "--abort names no scenario of this run: project-start"),
                         ([projects[0], "--full"], "needs --scenario with a project-"), ([projects[0], *plain], "needs --scenario with a project-")):
        with beta_bench(scripts, True) as b:
            before = beta_state(b)
            p, out = beta_run(b, args)
            expect(f"loop-beta, {' '.join(args)}", [] if p.returncode == 2 and wanted in out[-1] and beta_state(b) == before and not (b.dir / "count").read_text() else [p.returncode, out[-2:]])

    def calls(args, running):
        with beta_bench(scripts, running) as b:
            before = beta_state(b)
            p, out = beta_run(b, args(b))
            after = beta_state(b)
            expect(f"loop-beta, a whole run{named(args(b))}, app {'open' if running else 'closed'}",
                   {k: after[k] for k in after if after[k] != before[k]} or ("server —" not in "\n".join(out) and out) or ("NOT UNDONE" in "\n".join(out) and out))
            made = (b.dir / "count").read_text().splitlines()
            if "project-start" in args(b):
                result = json.loads(next((b.repo / "build/remote-loop").glob("beta-*/result.json")).read_text())
                saved = [call for call in made if call.startswith("batty project create")]
                expect("loop-beta, a Project was saved, opened and closed", [] if len(saved) == 1 and "error" not in result["scenarios"][0] else [saved, result["scenarios"][0].get("error")])
            if "server-restart" in args(b):
                again = [call for call in made if call.startswith("belfry-beta test-server --json --restart")]
                expect("loop-beta, the server restarted twice, and nothing stopped", [] if len(again) == 2 and not any(", stopped: " in line for line in out) else [again, out[-6:]])
            return made

    def struck(at, how, args, running, flag=None):
        with beta_bench(scripts, running) as b:
            if flag:
                (b.dir / flag).touch()
            before = beta_state(b)
            p, out = beta_run(b, args(b), (at, how))
            call = (b.dir / "count").read_text().splitlines()[at - 1:at]
            call = f"{at} ({call[0].replace(str(b.dir), '')[:60] if call else 'not reached'})"
            problems = []
            if how == signal.SIGKILL:
                killed, until = p.pid, time.monotonic() + 60
                p, out = beta_run(b, plain)
                # shlock keeps the lock of a dead process while the file is a few seconds old.
                while "holds the lock" in out[-1] and time.monotonic() < until:
                    time.sleep(1)
                    p, out = beta_run(b, plain)
                if not any("server —" in line for line in out):
                    problems.append((f"killed {killed}, then {p.pid}", out[-2:]))
            elif p.returncode == 1 and out[-1].startswith("CHECK REMOTE-BETA: FAILED"):
                pass  # it came in the cleanup after the verdict, which goes on
            elif p.returncode != 128 + how or "ERROR (interrupted)" not in out[-1]:
                problems.append((p.returncode, out[-2:]))
            after = beta_state(b)
            problems += [f"{k}: {after[k]}" for k in after if after[k] != before[k]]
            if b.group(p):
                problems.append(b.group(p))
            kept = b.home / "Library/Application Support/Batty Remote Loop"
            if kept.exists() and [f.name for f in kept.iterdir() if f.name not in ("Batty Beta.app", "new.app", "old.app")]:
                problems.append([f.name for f in kept.iterdir()])
            expect(f"loop-beta{named(args(b))}{f' ({flag})' if flag else ''}, {how.name} at call {call}", problems)

    plain_args, project_args, app_args = (lambda b: plain), (lambda b: projects), (lambda b: ["--app", str(b.dir / "new/Batty Beta.app"), *plain])
    with beta_bench(scripts, False) as b:
        (b.dir / "app-stays").touch()
        subprocess.run([str(b.bin / "open")], check=True)
        p, out = beta_run(b, plain)
        expect("loop-beta, Batty Beta doesn't quit", [] if p.returncode in (1, 2) and any("NOT UNDONE: " in line for line in out) else out[-4:])
    with beta_bench(scripts, True) as b:
        # Its parent has ended, as that of what a killed run left.
        alone = b.repo / "tools/alone.sh"
        alone.write_text(f'#!/bin/zsh -f\n{b.repo}/tools/run-remote-loop-beta.sh "$@" &\n')
        alone.chmod(0o755)
        p = b.start("tools/alone.sh", *plain)
        out = b.end(p)[1]
        expect("loop-beta, started by a process that has ended", [] if any("server —" in line for line in out) else out[-2:])
    with beta_bench(scripts, True) as b:
        (b.dir / "old-belfry").touch()
        before = beta_state(b)
        p, out = beta_run(b, restarts)
        made, after = (b.dir / "count").read_text(), beta_state(b)
        problems = [f"{k}: {after[k]}" for k in after if after[k] != before[k]]
        if p.returncode != 2 or "nothing was tested: server-restart" not in out[-1] or "--restart" in made or "batty remote open" in made:
            problems.append((p.returncode, out[-3:]))
        expect("loop-beta, a Belfry that can't restart its server", problems)
    made = calls(plain_args, True)
    calls(plain_args, False)
    whole, swapped = len(made), len(calls(app_args, True))
    print(f"a whole run makes {whole} calls, with --app {swapped}")
    for at in range(1, whole + 1, step):
        jobs += [(at, how, plain_args, True) for how in (INTERRUPTS[at // step % 3], signal.SIGKILL)]
    # The runner never hears of the Tab that this call opens.
    opens = next(n for n, call in enumerate(made, 1) if call.startswith("batty remote open"))
    jobs += [(opens, how, plain_args, True) for how in (signal.SIGINT, signal.SIGKILL)]
    # With a Project of the run's own among the user's: at each call that saves, opens or
    # closes it, and from there to the end of the cleanup.
    with_project = calls(project_args, True)
    first = next(n for n, call in enumerate(with_project, 1) if call.startswith("batty project create"))
    at_project = {n for n, call in enumerate(with_project, 1) if call.startswith(("batty project", "batty session close", "belfry-beta project"))}
    print(f"with a Project it makes {len(with_project)} calls, and saves it at the {first}th")
    for at in sorted(at_project | set(range(first, len(with_project) + 1, step))):
        jobs += [(at, how, project_args, True) for how in (INTERRUPTS[at % 3], signal.SIGKILL)]
    # Its server is killed and started again, twice: at each call from a while before to a while after.
    restarted = calls(lambda b: restarts, True)
    at_restart = [n for n, call in enumerate(restarted, 1) if call.startswith("belfry-beta test-server --json --restart")]
    print(f"with restarts it makes {len(restarted)} calls, and restarts at {at_restart}")
    for at in sorted({n for one in at_restart for n in range(one - 7, one + 6)}):
        jobs += [(at, how, lambda b: restarts, True) for how in (INTERRUPTS[at % 3], signal.SIGKILL)]
    # The runner hears a signal up to half a second later, when the server serves again. So here it
    # doesn't, and only its folder is there.
    jobs += [(at_restart[0], how, lambda b: restarts, True, "restart-hangs") for how in (*INTERRUPTS, signal.SIGKILL)]
    with beta_bench(scripts, True) as b:
        (b.dir / "port-taken").touch()
        before = beta_state(b)
        p, out = beta_run(b, restarts)
        after = beta_state(b)
        expect("loop-beta, the server's port is taken when it restarts", [f"{k}: {after[k]}" for k in after if after[k] != before[k]] + ([] if p.returncode == 2 and "the port is taken" in out[-1] else out[-3:]))
    for at in range(1, swapped - whole + 20, min(step, 3)):
        jobs += [(at, how, app_args, True) for how in (signal.SIGINT, signal.SIGKILL)]
    with ThreadPoolExecutor(3) as pool:
        list(pool.map(lambda job: struck(*job), jobs))


# --- This self-test ----------------------------------------------------------------------


def itself():
    """Interrupted at its start and in each part, once and twice, it leaves no
    process and no folder."""
    for part, after in (("build", 0), ("build", 4), ("ui-vm", 1), ("loop-beta", 0), ("loop-beta", 3), ("loop-beta", 6)):
        for how in INTERRUPTS:
            with tempfile.TemporaryDirectory(prefix="exit-selftest-self.") as folder:
                folder = Path(folder).resolve()
                env = {**os.environ, "TMPDIR": str(folder)}
                with starting:
                    if stopping:
                        sys.exit()
                    p = subprocess.Popen([sys.executable, "-I", __file__, part, "--step", "30"], env=env, text=True,
                                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
                    nested.append(p)
                for line in p.stdout:
                    if line.startswith("started") and not after or line.startswith("ok") and (after := after - 1) == 0:
                        break
                # The scripts are in sessions of their own, so none of them hears it.
                p.send_signal(how)
                p.send_signal(how)
                rest = p.stdout.read()
                rc = p.wait()
                nested.remove(p)
                until = time.monotonic() + 5  # a stand-in that had just started ends by itself
                while (left := [line for line in ps("pid=,command=", "-ax") if str(folder) in line]) and time.monotonic() < until:
                    time.sleep(0.2)
                problems = left + [f.name for f in folder.iterdir()]
                if rc != 128 + how or "FAIL" in rest or "Traceback" in rest:
                    problems.append((rc, rest[-400:]))
                expect(f"exit-selftest.py {part}, {how.name}", problems)


nested = []


def stop():
    """Nothing new starts from here on, and all that runs is ended."""
    global stopping
    with starting:
        stopping = True
    for p in list(nested):
        p.send_signal(signal.SIGTERM)
    for bench in list(benches):
        bench.clean()
    while nested and any(p.poll() is None for p in list(nested)):
        time.sleep(0.1)


def main():
    global BOUND
    ap = argparse.ArgumentParser()
    ap.add_argument("what", nargs="*", choices=[[], "self", "build", "ui-vm", "loop-vm", "loop-beta"], default=[])
    ap.add_argument("--step", type=int, default=7)
    ap.add_argument("--scripts", type=Path, default=REPO)
    ap.add_argument("--bound", type=int, default=BOUND)
    args = ap.parse_args()
    BOUND = args.bound
    what = args.what or ["self", "build", "ui-vm", "loop-vm", "loop-beta"]
    scripts = args.scripts.resolve()
    parts = {
        "self": itself,
        "build": lambda: build(scripts),
        "ui-vm": lambda: vm(scripts, "tools/run-ui-tests-vm.sh", "UI", [], ["resolvePackageDependencies", "build-for-testing", "cf - .", "app-warnings.log"]),
        "loop-vm": lambda: vm(scripts, "tools/run-remote-loop-vm.sh", "REMOTE", ["--scenario", "servers"], ["setup resolve", "scenario servers", "cf - ."]),
        "loop-beta": lambda: loop_beta(scripts, args.step),
    }
    # The parts run in a thread, so that a signal finds this one free to clean up.
    events = queue.SimpleQueue()

    def run():
        try:
            for name, part in parts.items():
                if name in what:
                    part()
            events.put(0)
        except BaseException:
            if not stopping:
                traceback.print_exc()
            events.put(-1)
    for how in INTERRUPTS:
        signal.signal(how, lambda number, _: events.put(number))
    print("started", flush=True)
    threading.Thread(target=run, daemon=True).start()
    ended = events.get()
    stop()
    if ended == 0:
        print(f"{cases} cases, {failed} failed")
    elif ended > 0:
        print("interrupted")
    sys.stdout.flush()
    # Not sys.exit, which waits for the threads of a pool.
    os._exit(128 + ended if ended > 0 else 1 if ended or failed else 0)


if __name__ == "__main__":
    main()
