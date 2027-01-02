#!/usr/bin/env python3
"""Self-test for tools/remote-loop-helper.py: what counts as a program in Batty Beta's
terminals, and putting its settings and files back. Uses a settings file of its own.

    python3 -I tools/remote-loop-helper-selftest.py
"""

import importlib.util
import json
import os
import plistlib
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

spec = importlib.util.spec_from_file_location("helper", Path(__file__).with_name("remote-loop-helper.py"))
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


def echo(connection):
    while data := connection.recv(100):
        if data.startswith(b"short"):
            left = helper.LARGE + len(b"short") - len(data)
            while left:
                left -= len(connection.recv(left))
            data = b"refused"
        connection.sendall(data)


def refuses(call, *args):
    try:
        call(*args)
    except SystemExit as end:
        return bool(end.code)
    return False


# 10 is the app, 20 BattyHost, 30 another program.
PROCESSES = """\
   10     1 /Applications/Batty Beta.app/Contents/MacOS/Batty Beta
   20     1 Contents/Resources/bin/BattyHost
   30     1 /Applications/Other.app/Contents/MacOS/Other
   11    10 /usr/bin/git
   21    20 -zsh
   31    30 /bin/zsh
   32    31 vim
"""
assert helper.programs(PROCESSES, [10], [20]) == [], "git of the app itself, an idle shell and another app don't count"
assert helper.programs(PROCESSES + "   22    21 /usr/local/bin/node\n", [10], [20]) == ["node"]
assert helper.programs(PROCESSES + "   23    20 -htop\n", [10], [20]) == ["htop"], "a Pane's own command has no shell"
assert helper.programs(PROCESSES + "   12    10 /usr/bin/login\n   13    12 -zsh\n   14    13 make\n", [10], [20]) == ["make"]
assert helper.programs(PROCESSES, [], []) == []

program, wrote = helper.Terminal.__new__(helper.Terminal), []
program.write = wrote.append
assert [program.do("editor", "300"), program.do("leave")] == [{}, {}]
assert wrote[0].startswith("\x1b[?1049h") and sum(map(len, wrote[1:-2])) >= 300 and wrote[-2].endswith("editor-1\neditor-2\n") and wrote[-1].endswith("\x1b[?1049l")

with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    domain, saved = str(root / "settings"), root / "saved.plist"

    def write(values):
        subprocess.run(["/usr/bin/defaults", "import", domain, "-"], input=plistlib.dumps(values), check=True)

    def read():
        return plistlib.loads(subprocess.run(["/usr/bin/defaults", "export", domain, "-"], capture_output=True, check=True).stdout)

    pin, own = "co.sstools.Batty.remoteTerminals.defaultServerPin", "co.sstools.Batty.remoteTerminals.ownTerminals"
    before = {"co.sstools.Batty.remoteTerminalsEnabled": False, pin: "user", own: b"\x00\x01", "co.sstools.Batty.themeName": "a"}
    write(before)
    helper.settings("save", domain, saved)
    write({"co.sstools.Batty.remoteTerminalsEnabled": True, "co.sstools.Batty.remoteAgentControl": True, pin: "test", own: b"\x02",
           "co.sstools.Batty.themeName": "b"})
    helper.settings("back", domain, saved)
    assert read() == {**before, "co.sstools.Batty.themeName": "b"}, "only the remote settings go back, with their types"
    subprocess.run(["/usr/bin/defaults", "delete", domain, own], check=True)
    helper.settings("back", domain, saved)
    assert read()[own] == b"\x00\x01"

    book, marker, kept = root / "book.json", root / "marker.json", root / "kept"
    book.write_text("user")
    book.chmod(0o600)
    helper.files("save", kept, book, marker)
    book.write_text("test")
    marker.write_text("test")
    for _ in range(2):
        helper.files("back", kept, book, marker)
        assert book.read_text() == "user" and book.stat().st_mode & 0o777 == 0o600 and not marker.exists()
    (kept / "book.json").unlink()
    assert refuses(helper.files, "back", kept, book, marker) and book.read_text() == "user", "a lost copy deletes nothing"

    # The run's second Session, also when nothing but its folder was recorded.
    def session(path, tab):
        return {"path": path, "root": {"split": {"direction": "vertical", "left": {"leaf": {"pane": {"id": "P", "tabs": [{"id": tab}]}}}, "right": {"leaf": {"pane": {"id": "P2", "tabs": [{"id": "user"}]}}}}}}
    layout = {"windows": [{"sessions": [session("/Users/x", "T1"), session("/x/my-loop-elsewhere-1", "T2")]}, {"sessions": [session("/x/loop-elsewhere-1", "T3")]}]}
    assert helper.session_tab(layout, "loop-elsewhere-1") == "T3"
    assert helper.session_tab(layout, "loop-elsewhere-2") == "" and helper.session_tab(layout, "") == ""

    assert helper.sessions(layout)[0]["path"] == "/Users/x"
    assert helper.tab_ids(helper.sessions(layout)[1]["root"]) == ["T2", "user"], "all Tabs of a Session"

    # Batty Beta's saved Projects. `write` is what the app does: all of them, in its own format.
    store, runs = root / "projects.json", "/private/var/folders/x/batty-remote-loop-beta"

    def written(*projects, **more):
        store.write_text(json.dumps({"version": 1, "projects": projects, **more}, indent=4))

    def ours(ident, folder=f"{runs}/state/terminals/project-start-1", **more):
        return {"id": ident, "name": f"Remote Loop {ident}", "rootPath": folder, "approvedCommandsHash": "x", **more}
    mine = {"id": "U1", "name": "Batty", "opacity": 0.3, "approvedCommandsHash": "abc", "lastOpenedAt": "2026-12-25T01:02:03.004Z"}
    theirs = {"id": "U2", "name": "Caf\u00e9", "remote": {"serverKeyHash": "p", "rootPath": "~/Developer"}}
    old = '{"projects" : [' + json.dumps(mine) + ",  " + json.dumps(theirs) + '], "version":1}\n'
    for n, (label, change, wanted) in enumerate((
            ("nothing was saved", lambda: None, None),
            ("the app wrote the same Projects", lambda: written(mine, theirs), None),
            ("the run's own", lambda: written(mine, ours("R1"), theirs, ours("R2", "/var/folders/x/batty-remote-loop-beta/state/y")), None),
            ("the user changed one meanwhile", lambda: written({**mine, "name": "New"}, theirs, ours("R1")), [{**mine, "name": "New"}, theirs]),
            ("the user opened one", lambda: written({**mine, "lastOpenedAt": "later"}, theirs), [{**mine, "lastOpenedAt": "later"}, theirs]),
            ("the user added one", lambda: written(mine, theirs, ours("U3", "/srv/work"), ours("R1")), [mine, theirs, ours("U3", "/srv/work")]),
            ("the user deleted one", lambda: written(mine, ours("R1")), [mine]),
            ("one that somebody shared", lambda: written(mine, theirs, ours("R1", isShared=True)), [mine, theirs, ours("R1", isShared=True)]),
            ("a folder that only begins like the run's", lambda: written(mine, theirs, ours("U4", runs + "-mine/x")), [mine, theirs, ours("U4", runs + "-mine/x")]),
            ("the file has gone", lambda: store.unlink(), None))):
        store.write_text(old)
        store.chmod(0o600)
        helper.projects("save", root / f"projects-{n}", store)
        change()
        for _ in range(2):  # a run that was killed while it undid
            helper.projects("back", root / f"projects-{n}", store, runs)
            assert store.read_text() == old if wanted is None else json.loads(store.read_text())["projects"] == wanted, label
            assert store.stat().st_mode & 0o777 == 0o600, label
        assert not list(root.glob("projects.json.part")), label
    store.unlink()
    helper.projects("save", root / "no-projects", store)
    written(ours("R1"))
    for _ in range(2):
        helper.projects("back", root / "no-projects", store, runs)
        assert not store.exists(), "there was no file"
    written(ours("R1"), mine)
    helper.projects("back", root / "no-projects", store, runs)
    assert json.loads(store.read_text())["projects"] == [mine], "the user's first Project"
    for unreadable in ("", "{", "[]", '{"projects": [{"name": "no id"}]}'):
        store.write_text(unreadable)
        assert refuses(helper.projects, "save", root / "unreadable", store), "a file that can't be read is left alone"
        assert refuses(helper.projects, "back", root / "projects-0", store, runs) and store.read_text() == unreadable
    store.write_text(old)
    assert refuses(helper.projects, "back", root / "never-saved", store, runs) and store.read_text() == old

    # Only the create rate limit is waited out, as a program in a terminal saw it and as saved here.
    LIMIT, saved_answer = "belfry-beta: create rate limit; retry in 3 s\n", root / "created.json"
    for code, said, wanted in ((1, LIMIT, 3), (1, LIMIT.replace("3 s", "0 s"), 1), (0, LIMIT, None), (1, "", None),
                               (1, "belfry-beta: terminal limit reached\n", None), (1, LIMIT + "belfry-beta: not permitted\n", None),
                               (1, "belfry-beta: too many requests for this terminal; retry in 3 s\n", None),
                               (11, "batty: Too many new terminals; try again in 9 s. Nothing was opened.\n", 9),
                               (11, "batty: Too many requests from this terminal; try again in 9 s.\n", None)):
        saved_answer.write_text(json.dumps({"exit": code, "stdout": "", "stderr": said, "seconds": 0.1}))
        assert helper.retry_after(saved_answer) == wanted, said
        saved_answer.write_text("" if code else '{"id": "r1"}')
        (root / "created.rc").write_text(f"{code}\n")
        (root / "created.err").write_text(said)
        assert helper.retry_after(saved_answer) == wanted, said

    # The scenarios' own loop around it, with a stand-in for `sleep` and for the create.
    def creating(*answers):
        for name in ("tries", "slept"):
            (root / name).write_text("")
        for n, said in enumerate(answers, 1):
            (root / f"answer-{n}").write_text(json.dumps({"exit": 1 if said else 0, "stdout": "", "stderr": said}))
        script = f"""
            source '{Path(__file__).with_name("remote-loop-scenarios.zsh")}'
            D='{root}' HELPER='{Path(__file__).with_name("remote-loop-helper.py")}'
            err() {{ print -r -- "$*" >&2; exit 3; }}
            sleep() {{ print -r -- "$1" >> "$D/slept"; SECONDS=$(( SECONDS + $1 )); }}
            create() {{ print x >> "$D/tries"; local n=$(( $(/usr/bin/grep -c x "$D/tries") )); (( n <= {len(answers)} )) || n={len(answers)}
                        /bin/cp "$D/answer-$n" "$D/created.json"; }}
            creating create"""
        subprocess.run(["/bin/zsh", "-f", "-c", script], check=True, timeout=60)
        return (root / "tries").read_text().count("x"), [int(n) for n in (root / "slept").read_text().split()], json.loads(saved_answer.read_text())["exit"]
    assert creating("") == (1, [], 0)
    assert creating(LIMIT, LIMIT.replace("3 s", "7 s"), "") == (3, [3, 7], 0), "it waits as long as the server says"
    assert creating("belfry-beta: not permitted\n") == (1, [], 1), "another refusal is the answer"
    tries, slept, code = creating(LIMIT.replace("3 s", "20 s"))
    assert code == 1 and tries == len(slept) + 1 and sum(slept) <= 60, "a limit that lasts is the answer, after a minute"

    # A command that the terminal's program doesn't wait for; the pipe says when it may end.
    terminal = helper.Terminal.__new__(helper.Terminal)
    terminal.folder, result = root, root / "started" / "ask.json"
    os.mkfifo(root / "gate")
    assert terminal.do("start", "ask", "/bin/sh", "-c", f"cat '{root}/gate'; echo no >&2; exit 12") == {}
    assert not result.exists(), "nothing is saved before the command has ended"
    (root / "gate").write_text("open")
    for one in threading.enumerate():
        if one is not threading.current_thread():
            one.join(30)
    assert {k: v for k, v in json.loads(result.read_text()).items() if k != "seconds"} == {"exit": 12, "stdout": "open", "stderr": "no\n"}


# The relay in a process of its own, so its signal and its end are its own too.
upstream = socket.create_server(("127.0.0.1", 0))
threading.Thread(target=lambda: [threading.Thread(target=echo, args=(upstream.accept()[0],), daemon=True).start() for _ in range(5)], daemon=True).start()
with socket.create_server(("127.0.0.1", 0)) as free:
    port = free.getsockname()[1]
with tempfile.TemporaryDirectory() as folder:
    fifo = Path(folder) / "ready"
    os.mkfifo(fifo)
    relay = subprocess.Popen([sys.executable, "-I", str(Path(__file__).with_name("remote-loop-helper.py")), "relay", str(port), str(upstream.getsockname()[1]), str(fifo)])
    try:
        assert fifo.read_text() == f"{relay.pid}\n"
        first = socket.create_connection(("127.0.0.1", port), timeout=30)
        first.sendall(b"a")
        assert first.recv(1) == b"a"
        relay.send_signal(signal.SIGUSR1)
        second = socket.create_connection(("127.0.0.1", port), timeout=30)
        first.sendall(b"b")
        second.sendall(b"c")
        assert second.recv(1) == b"c", "a new connection works"
        first.settimeout(0.2)
        try:
            assert False, f"a lost path passed {first.recv(1)!r}"
        except socket.timeout:
            pass

        # A large request fails once: its answer is lost, or the request itself. The marker
        # is a pipe, so reading it says that the relay has it.
        def lose(what):
            os.mkfifo(f"{fifo}.lose")
            relay.send_signal(signal.SIGUSR2)
            Path(f"{fifo}.lose").write_text(what + "\n")
            os.unlink(f"{fifo}.lose")
        for what in ("answer", "request"):
            lose(what)
            other = socket.create_connection(("127.0.0.1", port), timeout=30)
            other.sendall(b"question")
            assert other.recv(100) == b"question", "a question passes"
            other.sendall(b"x" * helper.LARGE)
            try:
                rest = other.recv(100)
            except ConnectionResetError:
                rest = b""
            assert rest == b"", f"the {what} came through"
            word, size = Path(f"{fifo}.lost").read_text().split()[-2:]
            assert word == what and int(size) >= helper.LARGE, (word, size)
            second.sendall(b"y" * helper.LARGE)
            got = b""
            while len(got) < helper.LARGE:
                got += second.recv(helper.LARGE)
            assert got == b"y" * helper.LARGE, "the next large one passes"

        # A refusal: the request got there whole, and the number says how short its answer was.
        lose("answer")
        with socket.create_connection(("127.0.0.1", port), timeout=30) as other:
            other.sendall(b"short" + b"x" * helper.LARGE)
            assert other.recv(100) == b"" and Path(f"{fifo}.lost").read_text().split()[-2:] == ["answer", "7"]
    finally:
        relay.terminate()
        relay.wait(30)


def sampled(main, total=100, title="Thread_1: Main Thread   DispatchQueue_<multiple>"):
    path = Path(tempfile.mkdtemp()) / "sample.txt"
    path.write_text(f"Call graph:\n    {total} {title}\n{main}    {total} Thread_2: other\n    + {total} -[CAContext waitForCommitId:timeout:]  (in QuartzCore) + 80\n")
    return helper.display_wait(path)


WAIT = "    + ! : | {} -[CAContext waitForCommitId:timeout:]  (in QuartzCore) + 80  [0x1]\n"
assert sampled(WAIT.format(98))
assert sampled(WAIT.format(98), title="Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)")
assert sampled(WAIT.format(40) + "    + 5 start  (in dyld)\n" + WAIT.format(12)), "two steps of one update"
assert not sampled(WAIT.format(49)), "it did something else for longer"
assert not sampled("    + 100 mach_msg  (in libsystem_kernel.dylib) + 24\n"), "only another thread waits for a frame"
assert not helper.display_wait("/nonexistent")
OWN = "    + ! : | {} layout  (in SwiftUI) + 80  [0x1]\n"
IDLE = "    + ! {0} __CFRunLoopRun  (in CoreFoundation) + 1188  [0x1]\n    + ! : {0} __CFRunLoopServiceMachPort  (in CoreFoundation) + 160  [0x1]\n"
NESTED = "    + ! {0} __CFRunLoopRun  (in CoreFoundation) + 820  [0x1]\n    + ! : {0} runModal  (in AppKit) + 8  [0x1]\n    + ! :   {0} __CFRunLoopRun  (in CoreFoundation) + 1188  [0x1]\n    + ! :     {0} __CFRunLoopServiceMachPort  (in CoreFoundation) + 160  [0x1]\n"
FIXTURES = Path(__file__).with_name("fixtures")
assert helper.display_wait(FIXTURES / "display-wait-first-list.txt"), "the kept sample of `first-list` counts"
assert helper.display_wait(FIXTURES / "display-wait-screen.txt"), "the kept sample of `screen` counts"
assert sampled(WAIT.format(40) + OWN.format(30) + IDLE.format(30)), "waiting for work isn't doing something"
assert not sampled(WAIT.format(30) + OWN.format(5) + IDLE.format(65)), "30 waits, 5 of its own work, 65 idle"
assert not sampled(WAIT.format(40) + OWN.format(45) + IDLE.format(15)), "40 waits, 45 of its own work, 15 idle"
assert not sampled(WAIT.format(40) + NESTED.format(60)), "40 waits, 60 idle in a nested run loop"


# `record` in the scenarios: what the VM asks twice. The stand-in for `batty` leaves its sample itself,
# since the real one is taken 1 s into the wait.
# `there` has the numbers of the calls whose answer shows what a poll waits for. A call too many ends as
# one that never returned. `more` gives how many calls were made and asked again, why it stopped, and the first answers.
def recorded(call, codes, waits=True, watched=True, steps="record one {call}", there=(), more=False):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        (root / "codes").write_text("\n".join(map(str, codes)) + "\n")
        body = WAIT.format(98) if waits else "    + 100 mach_msg  (in libsystem_kernel.dylib) + 24\n"
        (root / "waiting").write_text(f"Call graph:\n    100 Thread_1: Main Thread   DispatchQueue_<multiple>\n{body}")
        (root / "batty").write_text(f"""#!/bin/zsh -f
            print x >> '{root}/calls'
            /bin/cp '{root}/waiting' '{root}/app-sample-waiting-one.txt'
            n=$(/usr/bin/grep -c x '{root}/calls')
            [[ " {' '.join(map(str, there))} " == *" $n "* ]] && print '{{"there": true}}' || print '{{}}'
            code=$(/usr/bin/sed -n "${{n}}p" '{root}/codes')
            exit ${{code:-142}}""")
        (root / "batty").chmod(0o755)
        script = f"""
            source '{Path(__file__).with_name("remote-loop-scenarios.zsh")}'
            D='{root}' HELPER='{Path(__file__).with_name("remote-loop-helper.py")}' CLI='{root}/batty' WATCH_APP={1 if watched else "''"}
            err() {{ print -r -- "$*" > "$D/stopped"; exit 3; }}
            app_sample() {{ :; }}; app_said() {{ :; }}; sleep() {{ :; }}
            {steps.format(call=call)}"""
        subprocess.run(["/bin/zsh", "-f", "-c", script], timeout=60)
        text = lambda name: (root / name).read_text().strip() if (root / name).exists() else None
        if more:
            return text("calls").count("x"), len((text("display-waits.txt") or "").splitlines()), text("stopped"), sorted(p.name for p in root.glob("one-first*.rc"))
        return text("calls").count("x"), text("one.rc"), text("display-waits.txt"), text("one-first.rc"), text("stopped") is not None


assert recorded("list --json", [5, 0]) == (2, "0", "one: batty list --json", "5", False)
assert recorded("session info --json", [5, 0])[:2] == (2, "0")
assert recorded("tab close --tab T", [13, 0]) == (2, "0", "one: batty tab close", "13", False), "nothing was done"
for change in ("tab close --tab T", "tab new", "tab focus --tab T", "session close", "session focus"):
    assert recorded(change, [5, 0]) == (1, "5", None, None, False), f"{change} may have been done"
assert recorded("list --json", [5, 0], waits=False) == (1, "5", None, None, False), "the app did something else"
assert recorded("list --json", [5, 0], watched=False) == (1, "5", None, None, False), "not in the VM"
for second in (5, 13):
    assert recorded("list --json", [5, second]) == (2, str(second), "one: batty list --json", "5", True), "asked only once more"
assert recorded("tab close --tab T", [13, 13])[4] and recorded("tab close --tab T", [13, 5])[4]
for first in (13, 5):
    assert recorded("pane output --tab T --json", [first, 0]) == (2, "0", "one: batty pane output", str(first), False), "`pane output` is asked twice"
for change in ("pane split", "pane close"):
    assert recorded(f"{change} --pane P", [13, 0]) == (2, "0", f"one: batty {change}", "13", False), "nothing was done"
    assert recorded(f"{change} --pane P", [5, 0]) == (1, "5", None, None, False), f"{change} may have been done"

READ, NOT_IN_TIME = "pane output --tab T --json", "Batty Beta didn't get to `batty pane output` in time (one)"
for poll in ("wait_json 60 'it is there' one \"d.get('there')\" {call}", "unshown_until 60 one \"d.get('there')\" record {call}"):
    assert recorded(READ, [13, 0, 13], steps=poll, more=True) == (3, 1, NOT_IN_TIME, ["one-first.rc"]), "one second try for a poll"
    assert recorded(READ, [13, 0, 5], steps=poll, more=True)[:2] == (3, 1), "exit 5 after the second try stops it too"
    assert recorded(READ, [13, 0], steps=poll, there=[2], more=True) == (2, 1, None, ["one-first.rc"]), "a poll goes on after its second try"
    assert recorded(READ, [13, 0, 0], steps=poll, there=[3], more=True) == (3, 1, None, ["one-first.rc"]), "and asks until the state comes"
    assert recorded(READ, [13] * 9, steps=poll, more=True) == (2, 1, NOT_IN_TIME, ["one-first.rc"]), "a real hang stops a poll"
    assert recorded(READ, [13] * 9, waits=False, steps=poll, more=True) == (1, 0, NOT_IN_TIME, []), "a hang in the app's own work stops it at once"
assert recorded(READ, [13, 0] * 2, steps="record one {call}; record one {call}", more=True) == (4, 2, None, ["one-first-2.rc", "one-first.rc"]), "both first answers are kept"
assert recorded(READ, [13, 0] * 4, steps="; ".join(["record one {call}"] * 4), more=True)[:3] == (7, 3, NOT_IN_TIME), "three for a scenario"


# The folder of a test server that was killed (#1310): removed only when it is one and nobody serves it.
def dropped(home, sock=None, seconds=0.3):
    try:
        helper.remove_home(str(home), str(sock or home / "run/belfry.sock"), seconds)
        return None
    except SystemExit as problem:
        return str(problem)


with tempfile.TemporaryDirectory(dir="/private/tmp") as folder:
    root = Path(folder)

    def a_home(name="belfry-test-AbC123", mode=0o700):
        home = root / name
        (home / "run").mkdir(parents=True)
        (home / "test-server.json").write_text("key")
        home.chmod(mode)
        return home

    home = a_home()
    with socket.socket(socket.AF_UNIX) as serving:
        serving.bind(str(home / "run/belfry.sock"))
        serving.listen(16)
        assert "still serves" in dropped(home) and (home / "test-server.json").exists()
    assert dropped(home) is None and not home.exists(), "its socket's file is still there, and nobody answers"
    assert dropped(home) is None, "gone already"
    for name, mode, what in (("belfry-test-open", 0o755, "only this user"), ("Belfry", 0o700, "isn't a test server's"), ("Library/Application Support/belfry-test-x", 0o700, "isn't a test server's")):
        home = a_home(name, mode)
        assert what in dropped(home) and (home / "test-server.json").exists(), name
    home = a_home("belfry-test-real")
    (root / "belfry-test-link").symlink_to(home)
    assert "only this user" in dropped(root / "belfry-test-link") and home.exists()
    (home / "test-server.json").write_text(json.dumps({"instance": "test-mine", "key": "k"}))
    assert "not the loop's" in dropped(home) and home.exists(), "somebody else's test server"
    (home / "test-server.json").write_text(json.dumps({"instance": "test-loop-restart", "key": "k"}))
    assert "isn't a test server's" in dropped(home, root / "belfry.sock") and "isn't a test server's" in dropped("belfry-test-real", "belfry-test-real/run/s")
    assert dropped(home) is None and not home.exists()


# A signal that comes as soon as the guard's command runs ends that too.
with tempfile.TemporaryDirectory() as folder:
    noted = Path(folder) / "pid"
    for _ in range(10):
        one = subprocess.run([sys.executable, "-I", helper.__file__, "guard", str(os.getpid()), "/bin/sh", "-c", f"echo $$ > {noted}; kill -TERM $PPID; exec sleep 60"], timeout=30)
        try:
            os.kill(int(noted.read_text()), 0)
            raise AssertionError("the guard left its command running")
        except ProcessLookupError:
            assert one.returncode == 0


# Which command lines are the run's own server, and what a Belfry without the capability leads to.
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    (root / "home").write_text("/private/tmp/belfry-test-AbC123\n")
    (root / "result").mkdir()
    text = Path(__file__).with_name("remote-loop-scenarios.zsh").read_text()
    assert text.count("/bin/ps -wwo command= -p") == 1
    (root / "scenarios").write_text(text.replace("/bin/ps -wwo command= -p", "print -r --"))

    def shell(command):
        script = f"source '{root}/scenarios'; STATE='{root}' D='{root}/result'; {command}"
        return subprocess.run(["/bin/zsh", "-f", "-c", script], capture_output=True, text=True, timeout=60)

    for command, ours in (("/x/belfry-host-beta test-server --json --instance test-loop-loop", True), ("/x/belfry-host-beta test-server --json --restart /private/tmp/belfry-test-AbC123", True),
                          ("/x/belfry-host-beta test-server --json --restart /private/tmp/belfry-test-other", False), ("/x/belfry-host-beta test-server --json --restart /private/tmp/belfry-test-AbC1234", False),
                          ("/x/belfry-host-beta test-server --json --instance test-mine", False), ("/x/belfry-host serve", False), ("", False)):
        assert (shell(f"is_test_server '{command}'").returncode == 0) == ours, command
    (root / "home").unlink()
    assert shell("is_test_server '/x/belfry-host-beta test-server --json --restart '").returncode == 1, "no home was noted"

    for capabilities, offered in ((["testServer.handoff", "testServer.restart"], True), (["testServer.handoff"], False), (None, False)):
        (root / "ready.json").write_text(json.dumps({"pid": 1, "pairingCode": "secret", "pairingCodes": ["secret"], **({"capabilities": capabilities} if capabilities else {})}))
        (root / "result/not-run.txt").unlink(missing_ok=True)
        assert (shell("restart_offered").returncode == 0) == offered and (root / "result/not-run.txt").exists() != offered
        assert "secret" not in (root / "result/ready-before.json").read_text()

# The Bell Feed's permission prompts, one line for each change (#1354).
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    answers = [(0, {"entries": [{"id": "B1", "title": "make finished", "seen": False}]}), (0, {"entries": []}), (13, {}),
               *[(0, {"entries": [{"id": "B1", "title": None}, {"id": "E1", "title": "macOS on box shows a permission prompt or an ordinary alert.", "seen": False, "source": "remote"}]})] * 2, (0, "cut")]
    for n, (code, answer) in enumerate(answers):
        (root / f"{n}.json").write_text(json.dumps(answer) if code == 0 else "")
        (root / f"{n}.rc").write_text(str(code))
    cli = root / "batty"
    cli.write_text(f"""#!/bin/zsh -f
[[ "$*" == "bell list --json" ]] || exit 64
n=$(cat {root}/n 2>/dev/null || print 0); print $(( n + 1 )) > {root}/n
cat {root}/$n.json; exit $(<{root}/$n.rc)
""")
    cli.chmod(0o755)
    subprocess.run([sys.executable, "-I", "-c", "import importlib.util, sys\nspec = importlib.util.spec_from_file_location('h', sys.argv[1]); h = importlib.util.module_from_spec(spec); spec.loader.exec_module(h)\nh.bells(sys.argv[2], sys.argv[3], every=0, times=6)",
                    str(Path(__file__).with_name("remote-loop-helper.py")), str(cli), str(root / "bells.jsonl")], check=True, timeout=60)
    told = [json.loads(line) for line in (root / "bells.jsonl").read_text().splitlines()]
    assert all(one.pop("at") > 0 for one in told)
    assert told == [{"entries": []}, {"error": "exit 13"}, {"entries": [{"id": "E1", "tabID": None, "path": None, "seen": False, "repeatCount": None,
                    "title": "macOS on box shows a permission prompt or an ordinary alert."}]}, {"error": "unreadable"}], told

# No program is ended by its name (AGENTS.md), also not in a guest (#1354). Where a pid is looked up
# by name, nothing but `kill -0` may be there.
BY_NAME = re.compile(r"\b(?:pkill|killall)\b")
SIGNAL = re.compile(r"(?<![\w./-])(?:/bin/)?kill\b(?! +-0\b)|\bos\.kill\((?![^()]*, *0\))")
LOOKED_UP = re.compile(r"\bpgrep\b")


def ends_by_name(text):
    code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    return bool(BY_NAME.search(code) or LOOKED_UP.search(code) and SIGNAL.search(code))


for bad in ("/usr/bin/pkill -x PromptLab", "x || killall Dock", 'old=$(/usr/bin/pgrep -x a | head -1)\nkill "$old"', "kill $(pgrep -f a)", 'p=$(pgrep a)\n/bin/kill -TERM "$p"', "pgrep a\nos.kill(pid, 9)"):
    assert ends_by_name(bad), bad
for good in ("# never pkill", 'kill "$!"', 'pid=$(pgrep -x a)\nkill -0 "$pid"', "pgrep a\nos.kill(owner, 0)"):
    assert not ends_by_name(good), good
TOOLS = Path(__file__).parent
PROMPT_FILES = ["remote-loop-prompts.sh", "remote-loop-prompt-scenarios.zsh", "remote-loop-login.swift", "remote-loop-helper.py", "vm-guest-remote.sh", "run-remote-loop-vm.sh"]
for name in PROMPT_FILES:
    assert not ends_by_name((TOOLS / name).read_text()), f"{name} ends a program by its name"
PROMPT_SCENARIOS = (TOOLS / "remote-loop-prompt-scenarios.zsh").read_text()
# The Windows project's scripts that it runs: its scenario.sh ends Safari by name.
assert set(re.findall(r"scripts/guest/([\w.-]+)", PROMPT_SCENARIOS)) == {"promptlab.sh", "test-lib.sh"}

# What is ended instead: a script by its noted pid and what it waits for, and the server's own child.
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder).resolve()
    (root / "scripts/guest").mkdir(parents=True)
    (root / "scripts/guest/promptlab.sh").write_text(f"trap 'echo over >> {root}/over' EXIT\ntrap 'exit 143' TERM\n: > {root}/waits-$1\n/bin/sleep 300\n")
    (root / "promptwatch").symlink_to("/bin/sleep")
    began = f"source '{TOOLS}/remote-loop-scenarios.zsh'; source '{TOOLS}/remote-loop-prompt-scenarios.zsh'; LAB='{root}' LABS='{root}/labs' STATE='{root}' D='{root}'\n"
    shell = lambda script: subprocess.run(["/bin/zsh", "-f", "-c", began + script], capture_output=True, text=True, timeout=120)
    one = shell(f"""
lab_over || exit 10
lab a; lab b
until [[ -e '{root}/waits-a' && -e '{root}/waits-b' ]]; do sleep 0.1; done
until [[ -n "$(children "${{$(head -1 $LABS)%% *}}")" && -n "$(children "${{$(tail -1 $LABS)%% *}}")" ]]; do sleep 0.1; done
lab_over && exit 11
end_labs; wait_over 20 || exit 12
""")
    assert one.returncode == 0 and (root / "over").read_text() == "over\nover\n", (one.returncode, one.stderr)
    # A pid that another process has by now is left alone.
    one = shell("""
/bin/sleep 300 & other=$!
print -r -- "$other Thu Jan  1 00:00:00 1970" > $LABS
lab_over || exit 10
end_labs; end_noted $other "Thu Jan  1 00:00:00 1970"; end_noted $other ""
sleep 0.2; kill -0 $other || exit 11
end_noted $other "$(started_at $other)"; wait $other; (( $? == 143 )) || exit 12
""")
    assert one.returncode == 0, (one.returncode, one.stderr)
    # Of the server's children only promptwatch, and not one that somebody else started.
    one = shell(f"""
'{root}/promptwatch' 300 & foreign=$!
/bin/sh -c "/bin/sleep 300 & echo \\$! > '{root}/a'; '{root}/promptwatch' 300 & echo \\$! > '{root}/b'; wait" & server=$!
keep pid $server
until [[ -s '{root}/b' && -n "$(watch_child)" ]]; do sleep 0.1; done
found=$(watch_child)
[[ "${{found%% *}}" == "$(<'{root}/b')" ]] || code=10
new_watch "$found" && code=11
new_watch "1 x" || code=12
end_noted "${{found%% *}}" "${{found#* }}"
until ! is_still "${{found%% *}}" "${{found#* }}"; do sleep 0.1; done
[[ -z "$(watch_child)" ]] || code=13
kill -0 $foreign && kill -0 $(<'{root}/a') || code=14
kill $(<'{root}/a') $foreign; wait
exit ${{code:-0}}
""")
    assert one.returncode == 0, (one.returncode, one.stderr)

print("remote-loop-helper-selftest: passed")
