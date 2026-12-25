#!/usr/bin/env python3
"""Helpers for the remote loop's scenarios (#1251), tools/remote-loop-scenarios.zsh.

    remote-loop-helper.py relay <listen-port> <target-port> <ready-file>
    remote-loop-helper.py terminal <folder>
    remote-loop-helper.py tell <folder> <seconds> <command> [<argument>...]
    remote-loop-helper.py guard <pid> <command...>
    remote-loop-helper.py busy <app-pid,...> <host-pid,...>
    remote-loop-helper.py session-tab <batty-list-json> <folder-name>
    remote-loop-helper.py retry-after <saved-answer>
    remote-loop-helper.py settings save|back <defaults-domain> <file>
    remote-loop-helper.py files save|back <folder> <file>...

`relay` passes bytes between 127.0.0.1:<listen-port> and the test server, so
ending it is a dropped connection that leaves the server and its shells alone.
SIGUSR1 loses the path of the connections open at that moment: they stay open,
nothing passes any more, not even their end, and new ones work. <ready-file> has
the relay's pid.

`terminal` is the program that runs in a remote terminal. It does one thing at a
time, on request, so a scenario knows exactly what the terminal has printed:
`tell` writes <folder>/in/<n>, and the program answers in <folder>/out/<n>.json.

    lines <first> <last>  print "loop-<n>" for each n
    title <text>          set the terminal's title
    alert <text>          a notification in the output (OSC 9)
    cursor                ask the terminal where its cursor is. Only the client in
                          control answers, so the row counts what its screen shows
    stray                 what arrived on stdin that nothing here asked for
    run <argv...>         run a command, keep its output, exit code and seconds
    start <name> <argv...>  the same without waiting: <folder>/started/<name>.json
                          is there once the command has ended
    exit <code>           end

`guard` runs a command for as long as the process <pid> lives, so a runner that is
killed leaves nothing behind. `busy` prints the names of the programs that run in
Batty Beta's terminals, one a line; a shell that waits for input isn't one. BattyHost
runs a Pane's own command without a shell, so anything else right below it counts.

`session-tab` prints the first Tab of the Session whose folder has that name, which
only the run's own can have.

`retry-after` prints the seconds to wait when a saved `belfry create` was refused by the
server's create rate limit, and nothing for any other answer.

`settings` and `files` keep what Batty Beta and its gateway write about remote
servers, and put it back exactly, including what wasn't there.
"""

import json
import os
import plistlib
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import termios
import threading
import time
from pathlib import Path


def relay(listen, target, ready):
    lost = 0  # how many of the first connections have lost their path
    made = 0

    def lose_path(*_):
        nonlocal lost
        lost = made

    def pump(number, source, sink):
        try:
            while data := source.recv(65536):
                if number > lost:
                    sink.sendall(data)
        except OSError:
            pass
        if number <= lost:
            return
        for end in (source, sink):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    signal.signal(signal.SIGUSR1, lose_path)
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", listen))
    server.listen(64)
    Path(ready).write_text(f"{os.getpid()}\n")
    while True:
        client, _ = server.accept()
        try:
            upstream = socket.create_connection(("127.0.0.1", target), timeout=10)
            upstream.settimeout(None)
        except OSError:
            client.close()
            continue
        made += 1
        for pair in ((client, upstream), (upstream, client)):
            threading.Thread(target=pump, args=(made, *pair), daemon=True).start()


class Terminal:
    def __init__(self, folder):
        self.folder = Path(folder)
        self.unasked = b""
        attributes = termios.tcgetattr(0)
        # No echo and no line editing, so an answer from the client is read as it
        # comes. Output processing stays on.
        attributes[3] &= ~(termios.ICANON | termios.ECHO)
        termios.tcsetattr(0, termios.TCSANOW, attributes)

    def write(self, text):
        sys.stdout.write(text)
        sys.stdout.flush()

    def read(self, seconds):
        if select.select([0], [], [], seconds)[0]:
            data = os.read(0, 4096)
            if not data:
                sys.exit(0)
            return data
        return b""

    def drain(self):
        while data := self.read(0):
            self.unasked += data

    def cursor(self):
        self.drain()
        size = os.get_terminal_size(0)
        self.write("\x1b[6n")
        got, deadline = b"", time.monotonic() + 15
        while time.monotonic() < deadline:
            got += self.read(0.2)
            if found := re.search(rb"\x1b\[(\d+);(\d+)R", got):
                self.unasked += got[:found.start()] + got[found.end():]
                return {"row": int(found[1]), "column": int(found[2]), "rows": size.lines, "columns": size.columns}
        self.unasked += got
        return {"row": None, "column": None, "rows": size.lines, "columns": size.columns}

    def do(self, command, *words):
        if command == "lines":
            for n in range(int(words[0]), int(words[1]) + 1):
                self.write(f"loop-{n}\n")
            return {}
        if command == "title":
            self.write(f"\x1b]2;{words[0]}\x07")
            return {}
        if command == "alert":
            self.write(f"\x1b]9;{words[0]}\x07")
            return {}
        if command == "cursor":
            return self.cursor()
        if command == "stray":
            self.drain()
            return {"text": self.unasked.decode("latin-1")}
        if command == "run":
            return ran(words, 75)
        if command == "start":
            result = self.folder / "started" / f"{words[0]}.json"
            result.parent.mkdir(exist_ok=True)
            threading.Thread(target=lambda: save(result, ran(words[1:], 200)), daemon=True).start()
            return {}
        raise ValueError(f"unknown command {command}")

    def serve(self):
        for name in ("in", "out"):
            (self.folder / name).mkdir(parents=True, exist_ok=True)
        save(self.folder / "info.json", {"pid": os.getpid(), "folder": os.getcwd(), "terminal": os.environ.get("BELFRY_TERMINAL_ID")})
        n = 1
        while True:
            asked = self.folder / "in" / str(n)
            if not asked.exists():
                time.sleep(0.1)
                continue
            words = json.loads(asked.read_text())
            if words[0] == "exit":
                save(self.folder / "out" / f"{n}.json", {})
                sys.exit(int(words[1]))
            try:
                answer = self.do(*words)
            except Exception as problem:  # the scenario has to see it, whatever it is
                answer = {"error": f"{type(problem).__name__}: {problem}"}
            save(self.folder / "out" / f"{n}.json", answer)
            n += 1


def ran(words, limit):
    began = time.monotonic()
    done = subprocess.run(words, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=limit)
    return {"exit": done.returncode, "stdout": done.stdout, "stderr": done.stderr, "seconds": round(time.monotonic() - began, 1)}


def save(path, value):
    part = path.with_name(path.name + ".part")
    part.write_text(json.dumps(value))
    part.rename(path)


def tell(folder, seconds, *words):
    folder = Path(folder)
    n = len([p for p in (folder / "in").iterdir() if p.name.isdigit()]) + 1
    save(folder / "in" / str(n), words)
    answer, deadline = folder / "out" / f"{n}.json", time.monotonic() + float(seconds)
    while not answer.exists():
        if time.monotonic() > deadline:
            sys.exit(f"the terminal didn't answer '{words[0]}' in {seconds} s")
        time.sleep(0.1)
    text = answer.read_text()
    print(text)
    if problem := json.loads(text).get("error"):
        sys.exit(f"the terminal failed '{words[0]}': {problem}")


def guard(owner, *command):
    child = subprocess.Popen(command)

    def end(*_):
        child.terminate()
        # A process that a scenario froze can't end.
        child.send_signal(signal.SIGCONT)
        try:
            child.wait(15)
        except subprocess.TimeoutExpired:
            child.kill()
        sys.exit(0)

    for one in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(one, end)
    while child.poll() is None:
        try:
            os.kill(owner, 0)
        except OSError:
            end()
        time.sleep(0.5)
    sys.exit(child.returncode)


SHELLS = {"zsh", "bash", "sh", "fish", "login"}


def programs(listed, apps, hosts):
    children = {}
    for line in listed.splitlines():
        pid, parent, name = line.split(None, 2)
        children.setdefault(int(parent), []).append((int(pid), Path(name).name.lstrip("-")))
    found = []

    def walk(pid, in_terminal):
        for child, name in children.get(pid, []):
            shell = name in SHELLS
            if in_terminal and not shell:
                found.append(name)
            walk(child, in_terminal or shell)
    for root in apps:
        walk(root, False)
    for root in hosts:
        walk(root, True)
    return found


def busy(apps, hosts):
    listed = subprocess.run(["/bin/ps", "-axwwo", "pid=,ppid=,comm="], capture_output=True, text=True, errors="replace", check=True).stdout
    for name in programs(listed, *([int(pid) for pid in pids.split(",") if pid] for pids in (apps, hosts))):
        print(json.dumps(name))


def session_tab(tree, folder):
    def first(node):
        if isinstance(node, dict):
            return node["tabs"][0]["id"] if node.get("tabs") else next(filter(None, map(first, node.values())), "")
        return next(filter(None, map(first, node)), "") if isinstance(node, list) else ""
    return next((first(s["root"]) for w in tree["windows"] for s in w["sessions"] if folder and Path(s.get("path") or "").name == folder), "")


# All that Batty keeps about remote servers in its settings, the opt-in and the
# agents' setting among it.
REMOTE_SETTINGS = ("co.sstools.Batty.remote", "co.sstools.Batty.gitStatus.recentFoldersByServer")


RATE_LIMIT = re.compile(r"[\w-]+: create rate limit; retry in (\d+) s\n?")


def retry_after(path):
    """`tell` saves one document with the exit code and stderr, `save` a file for each."""
    path = Path(path)
    try:
        answer = json.loads(path.read_text())
    except ValueError:
        answer = None
    if isinstance(answer, dict) and "exit" in answer:
        code, said = answer["exit"], answer["stderr"]
    else:
        code, said = int(path.with_suffix(".rc").read_text()), path.with_suffix(".err").read_text()
    found = RATE_LIMIT.fullmatch(said)
    return max(1, int(found[1])) if code and found else None


def remote_settings(domain):
    out = subprocess.run(["/usr/bin/defaults", "export", domain, "-"], capture_output=True, check=True, timeout=20).stdout
    return {key: value for key, value in plistlib.loads(out).items() if key.startswith(REMOTE_SETTINGS)}


def settings(action, domain, file):
    file = Path(file)
    if action == "save":
        file.write_bytes(plistlib.dumps(remote_settings(domain)))
        return
    before, now = plistlib.loads(file.read_bytes()), remote_settings(domain)
    for key in now.keys() - before.keys():
        subprocess.run(["/usr/bin/defaults", "delete", domain, key], check=True, timeout=20)
    changed = {key: value for key, value in before.items() if key not in now or now[key] != value}
    if changed:
        subprocess.run(["/usr/bin/defaults", "import", domain, "-"], input=plistlib.dumps(changed), check=True, timeout=20)
    if remote_settings(domain) != before:
        sys.exit("the settings differ from the saved ones")


def files(action, folder, *paths):
    folder = Path(folder)
    if action == "save":
        folder.mkdir(parents=True)
    for path in map(Path, paths):
        kept, gone = folder / path.name, folder / (path.name + ".absent")
        if action == "save":
            if path.exists():
                shutil.copy2(path, kept)
            else:
                gone.touch()
        elif kept.exists():
            part = path.with_name(path.name + ".part")
            shutil.copy2(kept, part)
            part.replace(path)
        elif gone.exists():
            path.unlink(missing_ok=True)
        else:
            sys.exit(f"nothing says what {path.name} was")


if __name__ == "__main__":
    if signal.getsignal(signal.SIGINT) is signal.default_int_handler:
        signal.signal(signal.SIGINT, signal.SIG_DFL)  # no traceback after the runner's last line
    what, rest = sys.argv[1], sys.argv[2:]
    if what == "relay":
        relay(int(rest[0]), int(rest[1]), rest[2])
    elif what == "terminal":
        Terminal(rest[0]).serve()
    elif what == "tell":
        tell(*rest)
    elif what == "guard":
        guard(int(rest[0]), *rest[1:])
    elif what == "busy":
        busy(*rest)
    elif what == "session-tab":
        print(session_tab(json.loads(Path(rest[0]).read_text()), rest[1]))
    elif what == "retry-after":
        print(retry_after(rest[0]) or "")
    elif what == "settings":
        settings(*rest)
    elif what == "files":
        files(*rest)
    else:
        sys.exit(f"unknown: {what}")
