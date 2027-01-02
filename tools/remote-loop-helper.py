#!/usr/bin/env python3
"""Helpers for the remote loop's scenarios (#1251), tools/remote-loop-scenarios.zsh.

    remote-loop-helper.py relay <listen-port> <target-port> <ready-file>
    remote-loop-helper.py terminal <folder>
    remote-loop-helper.py tell <folder> <seconds> <command> [<argument>...]
    remote-loop-helper.py guard <pid> <command...>
    remote-loop-helper.py busy <app-pid,...> <host-pid,...>
    remote-loop-helper.py session-tab <batty-list-json> <folder-name>
    remote-loop-helper.py session-tabs <batty-list-json> <session>
    remote-loop-helper.py session-of <batty-list-json> <tab>
    remote-loop-helper.py retry-after <saved-answer>
    remote-loop-helper.py bells <batty> <file>
    remote-loop-helper.py settings save|back <defaults-domain> <file>
    remote-loop-helper.py files save|back <folder> <file>...
    remote-loop-helper.py projects save <folder> <projects.json>
    remote-loop-helper.py projects back <folder> <projects.json> <run-folder>
    remote-loop-helper.py home <home> <socket>

`relay` passes bytes between 127.0.0.1:<listen-port> and the test server, so
ending it is a dropped connection that leaves the server and its shells alone.
SIGUSR1 loses the path of the connections open at that moment: they stay open,
nothing passes any more, not even their end, and new ones work. <ready-file> has
the relay's pid. SIGUSR2 makes the next large request fail once, which is a Project's
start: <ready-file>.lose says what gets lost, `answer` (the server gets it all and does
it, and the connection ends without its answer) or `request` (the server never gets all
of it). A line in <ready-file>.lost then has the word and how many bytes were lost. A
refusal is a short answer, so the number tells whether the server did it.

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

Each start of it adds a line to <folder>/starts, which counts how often it ran.

`guard` runs a command for as long as the process <pid> lives, so a runner that is
killed leaves nothing behind. `busy` prints the names of the programs that run in
Batty Beta's terminals, one a line; a shell that waits for input isn't one. BattyHost
runs a Pane's own command without a shell, so anything else right below it counts.

`session-tab` prints the first Tab of the Session whose folder has that name, which
only the run's own can have. `session-tabs` prints every Tab of a Session, one a line,
and `session-of` the Session that has a Tab.

`display-wait` exits 0 when a `sample` of the app shows its main thread waiting for the
window server to show a frame, and 1 for anything else.

`bells` asks `batty bell list` over and over until it is ended, and adds a line to <file>
each time the rows of permission prompts changed (#1354), or that there was no answer.

`retry-after` prints the seconds to wait when a saved `belfry create`, `batty pane split` or `tab new` was refused by the
server's create rate limit, and nothing for any other answer.

`settings` and `files` keep what Batty Beta and its gateway write about remote
servers, and put it back exactly, including what wasn't there.

`projects` does that for Batty Beta's saved Projects, while it is closed. The run's own
are those that weren't there before, aren't shared and have their folder on the server
inside <run-folder>. When nothing else changed, the file gets its old bytes back.
Otherwise somebody else changed a Project meanwhile, and only the run's own are removed.
Approvals of startup commands are in the same file, in each Project.

`home` removes the folder of a test server that was killed and not started again, which
has the server's key. Nothing else: only a `belfry-test-` folder of this user's own that
nobody else can enter, outside Application Support, of an instance `test-loop-…`, and only
once nothing answers on its socket. One that is gone already is fine.
"""

import json
import os
import plistlib
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import termios
import threading
import time
from pathlib import Path


# More than a connection's handshake or a question sends before the server speaks, and
# less than the start of a Project with long names. TLS hides everything but the size.
LARGE = 4096
# After the first lost bytes of an answer: a short one has no more to come.
REST = 10


def relay(listen, target, ready):
    lost = 0  # how many of the first connections have lost their path
    made = 0
    lose = None  # what the next large request loses

    def lose_path(*_):
        nonlocal lost
        lost = made

    def lose_next(*_):
        nonlocal lose
        lose = Path(ready + ".lose").read_text().strip()

    def note(what, size):
        with open(ready + ".lost", "a") as file:
            file.write(f"{what} {size}\n")

    def pump(number, source, sink, upward, connection):
        nonlocal lose
        dropped = 0
        try:
            while data := source.recv(65536):
                if upward:
                    connection["sent"] += len(data)
                    if lose and connection["sent"] >= LARGE:
                        what, lose = lose, None
                        if what == "request":
                            note(what, connection["sent"])
                            break
                        connection["cut"] = True
                elif connection["cut"]:
                    # Not at its first bytes: the server may not have the whole request yet.
                    dropped += len(data)
                    if dropped >= LARGE:
                        break
                    source.settimeout(REST)
                    continue
                else:
                    connection["sent"] = 0
                if number > lost:
                    sink.sendall(data)
        except OSError:
            pass
        if not upward and connection["cut"]:
            note("answer", dropped)
        if number <= lost:
            return
        for end in (source, sink):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    signal.signal(signal.SIGUSR1, lose_path)
    signal.signal(signal.SIGUSR2, lose_next)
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
        connection = {"sent": 0, "cut": False}
        for pair in ((client, upstream, True), (upstream, client, False)):
            threading.Thread(target=pump, args=(made, *pair, connection), daemon=True).start()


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
        if command == "editor":
            # A full-screen program that has printed `words[0]` bytes since its start.
            self.write("\x1b[?1049h\x1b[?2004h")
            line = "old-" + "x" * 95 + "\n"
            for _ in range(int(words[0]) // len(line) + 1):
                self.write(line)
            self.write("\x1b[2J\x1b[Heditor-1\neditor-2\n")
            return {}
        if command == "leave":
            self.write("\x1b[?2004l\x1b[?1049l")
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
        with open(self.folder / "starts", "a") as starts:
            starts.write(f"{os.getpid()}\n")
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
    asked = False

    def ask(*_):
        nonlocal asked
        asked = True

    # Before the command starts, or a signal in between would leave it running with nobody to end it.
    for one in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(one, ask)
    child = subprocess.Popen(command)
    while child.poll() is None:
        try:
            os.kill(owner, 0)
        except OSError:
            asked = True
        if asked:
            child.terminate()
            # A process that a scenario froze can't end.
            child.send_signal(signal.SIGCONT)
            try:
                child.wait(15)
            except subprocess.TimeoutExpired:
                child.kill()
            sys.exit(0)
        time.sleep(0.1)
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


def tab_ids(node):
    if isinstance(node, dict):
        return [t["id"] for t in node.get("tabs") or []] + [i for key, value in node.items() if key != "tabs" for i in tab_ids(value)]
    return [i for value in node for i in tab_ids(value)] if isinstance(node, list) else []


def sessions(tree):
    return [s for w in tree["windows"] for s in w["sessions"]]


# All that Batty keeps about remote servers in its settings, the opt-in and the
# agents' setting among it.
REMOTE_SETTINGS = ("co.sstools.Batty.remote", "co.sstools.Batty.gitStatus.recentFoldersByServer")


RATE_LIMIT = re.compile(r"[\w-]+: create rate limit; retry in (\d+) s\n?"
                        r"|batty: Too many new terminals; try again in (\d+) s\. Nothing was opened\.\n?")


def prompt_rows(reply):
    """The Bell Feed's permission prompts, whose text is Batty's own and begins like this."""
    keys = ("id", "tabID", "path", "title", "seen", "repeatCount")
    return [{key: row.get(key) for key in keys} for row in reply["entries"] if (row.get("title") or "").startswith("macOS ")]


def bells(cli, file, every=0.3, times=None):
    last = None
    while times is None or times > 0:
        times = None if times is None else times - 1
        try:
            reply = subprocess.run([cli, "bell", "list", "--json"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
            now = {"entries": prompt_rows(json.loads(reply.stdout))} if reply.returncode == 0 else {"error": f"exit {reply.returncode}"}
        except subprocess.TimeoutExpired:
            now = {"error": "no answer in 20 s"}
        except (ValueError, KeyError, TypeError, AttributeError):
            now = {"error": "unreadable"}
        if now != last:
            last = now
            with open(file, "a") as out:
                out.write(json.dumps({"at": round(time.time(), 3), **now}) + "\n")
        time.sleep(every)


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
    return max(1, int(found[1] or found[2])) if code and found else None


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


def projects(action, folder, path, run_folder=""):
    folder, path = Path(folder), Path(path)
    kept, gone = folder / path.name, folder / (path.name + ".absent")

    def read(file):
        try:
            data = json.loads(file.read_bytes())
            if not all(isinstance(p.get("id"), str) for p in data["projects"]):
                raise ValueError
            return data
        except (ValueError, KeyError, TypeError, AttributeError):
            sys.exit(f"{path} can't be read")

    if action == "save":
        if path.exists():
            read(path)
        files("save", folder, path)
        return
    if not (kept.exists() or gone.exists()):
        sys.exit(f"nothing says what {path.name} was")
    before = read(kept) if kept.exists() else {"projects": []}
    if path.exists():
        now, known = read(path), {p["id"] for p in before["projects"]}

        def own(project):
            # Foundation writes /private/var as /var.
            root, inside = (str(one).removeprefix("/private") for one in (project.get("rootPath"), run_folder))
            return project["id"] not in known and not project.get("isShared") and len(inside) > 1 and root.startswith(inside + "/")
        left = [p for p in now["projects"] if not own(p)]
        same = left == before["projects"] and (gone.exists() or {**now, "projects": 0} == {**before, "projects": 0})
        if not same:
            if len(left) == len(now["projects"]):
                return
            part = path.with_name(path.name + ".part")
            part.write_text(json.dumps({**now, "projects": left}, indent=2, sort_keys=True, ensure_ascii=False))
            shutil.copymode(path, part)
            part.replace(path)
            return
    files("back", folder, path)


def answers(path):
    with socket.socket(socket.AF_UNIX) as one:
        try:
            one.connect(str(path))
            return True
        except OSError:
            return False


def remove_home(home, sock, seconds=20):
    home = Path(home)
    if not home.is_absolute() or not home.name.startswith("belfry-test-") or "/Library/Application Support/" in f"{home}/" or not sock.startswith(f"{home}/"):
        sys.exit(f"{home} isn't a test server's folder")
    try:
        info = home.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        sys.exit(f"{home} isn't a folder that only this user can enter")
    try:
        instance = json.loads((home / "test-server.json").read_text())["instance"]
    except (OSError, ValueError, KeyError, TypeError):
        instance = None  # stopped before it was written
    if instance is not None and not str(instance).startswith("test-loop-"):
        sys.exit(f"{home} is the test server {instance}'s, not the loop's")
    deadline = time.monotonic() + seconds
    while answers(sock):
        if time.monotonic() > deadline:
            sys.exit(f"a test server still serves {home}")
        # Not faster: one that stands still accepts nothing, and refuses once its queue is full.
        time.sleep(1)
    shutil.rmtree(home)


def display_wait(path):
    """Whether a `sample` of the app shows a main thread that was held up until the window server
    showed a frame, as in a VM without a display: for at least half of the time in which it did
    something, and for a third of the whole. The sample can go on after the hold-up, when the
    main run loop only waits for work."""
    try:
        text = Path(path).read_text(errors="replace")
    except OSError:
        return False
    main = re.search(r"^ {4}(\d+) Thread_\S+(?:: Main Thread| +DispatchQueue_1: com\.apple\.main-thread)[^\n]*\n((?: {4}\+[^\n]*\n)*)", text, re.M)
    if not main:
        return False
    total, waits, idle, above = int(main[1]), 0, 0, []
    for line in re.finditer(r"^([ +!:|]*)(\d+) (.*?)(?:  \(in |$)", main[2], re.M):
        depth, count, name = len(line[1]), int(line[2]), line[3]
        while above and above[-1][0] >= depth:
            above.pop()
        callers = [caller for _, caller in above]
        if name == "-[CAContext waitForCommitId:timeout:]":
            waits += count
        elif name == "__CFRunLoopServiceMachPort" and callers[-1:] == ["__CFRunLoopRun"] and callers.count("__CFRunLoopRun") == 1:
            idle += count
        above.append((depth, name))
    return waits > 0 and 2 * waits >= total - idle and 3 * waits >= total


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
    elif what == "session-tabs":
        print(*[i for s in sessions(json.loads(Path(rest[0]).read_text())) if s["id"] == rest[1] for i in tab_ids(s["root"])], sep="\n")
    elif what == "session-of":
        print(next((s["id"] for s in sessions(json.loads(Path(rest[0]).read_text())) if rest[1] in tab_ids(s["root"])), ""))
    elif what == "retry-after":
        print(retry_after(rest[0]) or "")
    elif what == "bells":
        bells(*rest)
    elif what == "display-wait":
        sys.exit(0 if display_wait(rest[0]) else 1)
    elif what == "settings":
        settings(*rest)
    elif what == "files":
        files(*rest)
    elif what == "projects":
        projects(*rest)
    elif what == "home":
        remove_home(*rest)
    else:
        sys.exit(f"unknown: {what}")
