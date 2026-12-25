#!/usr/bin/env python3
"""Self-test for tools/remote-loop-helper.py: what counts as a program in Batty Beta's
terminals, and putting its settings and files back. Uses a settings file of its own.

    python3 -I tools/remote-loop-helper-selftest.py
"""

import importlib.util
import json
import os
import plistlib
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
        return {"path": path, "root": {"split": {"children": [{"leaf": {"pane": {"id": "P", "tabs": [{"id": tab}, {"id": "user"}]}}}]}}}
    layout = {"windows": [{"sessions": [session("/Users/x", "T1"), session("/x/my-loop-elsewhere-1", "T2")]}, {"sessions": [session("/x/loop-elsewhere-1", "T3")]}]}
    assert helper.session_tab(layout, "loop-elsewhere-1") == "T3"
    assert helper.session_tab(layout, "loop-elsewhere-2") == "" and helper.session_tab(layout, "") == ""

    # Only the create rate limit is waited out, as a program in a terminal saw it and as saved here.
    LIMIT, saved_answer = "belfry-beta: create rate limit; retry in 3 s\n", root / "created.json"
    for code, said, wanted in ((1, LIMIT, 3), (1, LIMIT.replace("3 s", "0 s"), 1), (0, LIMIT, None), (1, "", None),
                               (1, "belfry-beta: terminal limit reached\n", None), (1, LIMIT + "belfry-beta: not permitted\n", None),
                               (1, "belfry-beta: too many requests for this terminal; retry in 3 s\n", None)):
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
threading.Thread(target=lambda: [threading.Thread(target=echo, args=(upstream.accept()[0],), daemon=True).start() for _ in range(2)], daemon=True).start()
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
    finally:
        relay.terminate()
        relay.wait(30)
print("remote-loop-helper-selftest: passed")
