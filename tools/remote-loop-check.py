#!/usr/bin/env python3
"""Judge one run of tools/run-remote-loop-vm.sh and write its result.json (#1251).

    python3 -I tools/remote-loop-check.py --results DIR --out FILE --scenarios a,b \\
        [--batty SHA] [--belfry SHA] [--belfry-pin TEXT] [--started-at ISO] [--seconds N] \\
        [--step-error NAME=TEXT]... [--error TEXT] [--expect CHECK=JSON]...

DIR holds what tools/vm-guest-remote.sh saved: one folder per scenario, plus
`launch`, `server` and `collect`. The guest only records; every verdict is made here.

A check whose expectation doesn't hold is FAILED. Something that can't be
judged (a step that stopped, a missing, empty or cut-off file) is ERROR.
FAILED outranks ERROR, and neither can end as PASSED. The last line printed is
`CHECK REMOTE: PASSED|FAILED|ERROR (detail)`; exit 0, 1 or 2.

A check in KNOWN fails because of an open issue. It is reported and doesn't fail
the run; when it passes, the run is FAILED until its line here is removed.

Everything read from the guest is data: it is printed as a JSON string, with
control characters escaped and cut to a fixed length.

--expect replaces the expected value of one check, to prove in a real run that
the check can fail. A run with --expect never ends as PASSED.
"""

import argparse
import json
import sys
from pathlib import Path

SERVER = "UITest Server"
PIN = "2" * 64
HOST = "uitest.invalid"
TERMINALS = ["uitest-agent", "uitest-controlled-elsewhere", "uitest-disconnected", "uitest-ended", "uitest-needs-you"]
DISCONNECTED = "uitest-disconnected"
ELSEWHERE = "uitest-controlled-elsewhere"
SHOWN_TITLE = "uitest-remote-ready"
MAX_BYTES = 5_000_000
MISSING = object()

# Check id: the open issue, or the fault, that makes it fail.
KNOWN = {
    "half-open/noticed": "#0921",
    # Batty doesn't read a server's capabilities before the first attach, so after
    # `belfry hosts pair` the first Tab doesn't say that it takes requests.
    "create/takes-requests": "not filed: the first attach doesn't know what the server offers",
}

LATER = [(name, "needs #1251 part E") for name in ("notify", "background", "declined", "project", "show", "question-drop", "never")]


def quoted(value, limit=90):
    if value is MISSING:
        return "nothing"
    text = json.dumps(value, sort_keys=True)
    return text if len(text) <= limit else text[:limit - 3] + "..."


class Unreadable(Exception):
    """The evidence can't be judged: ERROR."""


class Stop(Exception):
    """A failed check leaves nothing further to judge."""


class Scenario:
    def __init__(self, root, name, overrides):
        self.root, self.name, self.overrides = root, name, overrides
        self.checks = []

    def text(self, file):
        path = self.root / self.name / file
        shown = f"{self.name}/{file}"
        if path.is_symlink() or not path.is_file():
            raise Unreadable(f"{shown} is missing")
        if path.stat().st_size > MAX_BYTES:
            raise Unreadable(f"{shown} is too large")
        return path.read_text(encoding="utf-8", errors="replace")

    def load(self, file):
        text = self.text(file)
        if not text.strip():
            why = ""
            try:
                stem = file.removesuffix(".json")
                why = f" (exit {quoted(self.text(stem + '.rc').strip())}, stderr {quoted(self.text(stem + '.err').strip())})"
            except Unreadable:
                pass
            raise Unreadable(f"{self.name}/{file} is empty{why}")
        try:
            data = json.loads(text)
        except (ValueError, RecursionError):
            raise Unreadable(f"{self.name}/{file} isn't complete JSON") from None
        if not isinstance(data, dict):
            raise Unreadable(f"{self.name}/{file} isn't a JSON object")
        return data

    def check(self, check, actual, expected, needed=False):
        ident = f"{self.name}/{check}"
        if ident in self.overrides:
            expected = self.overrides[ident]
        ok = actual is not MISSING and type(actual) is type(expected) and actual == expected
        entry = {"id": ident, "status": "passed" if ok else "failed", "expected": expected, "actual": None if actual is MISSING else actual}
        if ident in KNOWN and ident not in self.overrides:
            entry["known"] = KNOWN[ident]
            entry["status"] = "failed" if ok else "known"
            if ok:
                entry["expected"] = f"a failure ({KNOWN[ident]}); if that is fixed, remove the check from KNOWN"
        self.checks.append(entry)
        if needed and not ok:
            raise Stop
        return ok

    def reply(self, stem):
        """A call that must succeed; a refusal is a failed check, not an error."""
        data = self.load(stem + ".json")
        error = data.get("error")
        answer = "reply" if error is None else f"error {error.get('kind') if isinstance(error, dict) else error}"
        self.check(f"{stem}-answered", answer, "reply", needed=True)
        self.check(f"{stem}-exit-code", self.text(stem + ".rc").strip(), "0")
        return data

    def refusal(self, stem):
        data = self.load(stem + ".json")
        error = data.get("error")
        return error.get("kind", MISSING) if isinstance(error, dict) else "no error"


def rows(value):
    return [row for row in value if isinstance(row, dict)] if isinstance(value, list) else []


def terminals(reply):
    return {row.get("id"): row for row in rows(reply.get("terminals"))}


def panes(tree):
    """Every Pane in a `batty list --json` reply, in order."""
    found = []

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("tabs"), list):
                found.append(node)
                return
            for key in sorted(node):
                walk(node[key])
        elif isinstance(node, list):
            for child in node:
                walk(child)
    walk(tree.get("windows"))
    return found


def layout(tree):
    """What a refused verb must not change. Titles and folders are left out:
    a shell that is still starting changes them by itself."""
    return {
        "windows": [{"id": w.get("id"), "selected": w.get("selectedSessionID"), "sessions": [s.get("id") for s in rows(w.get("sessions"))]}
                    for w in rows(tree.get("windows"))],
        "panes": [{"id": p.get("id"), "active": p.get("activeTabID"), "tabs": [t.get("id") for t in rows(p.get("tabs"))]} for p in panes(tree)],
    }


def pane_of(tree, tab):
    for pane in panes(tree):
        if tab in [t.get("id") for t in rows(pane.get("tabs"))]:
            return pane.get("id")
    return "no Pane"


def ident(reply, key):
    value = reply.get(key)
    return value if isinstance(value, str) and value else MISSING


# --- Scenarios ---------------------------------------------------------------

def servers(s):
    found = rows(s.reply("servers").get("servers"))
    s.check("count", len(found), 1, needed=True)
    s.check("name", found[0].get("name", MISSING), SERVER)
    s.check("pin", found[0].get("pin", MISSING), PIN)


def list_(s):
    reply = s.reply("list")
    found = terminals(reply)
    s.check("ended", terminals(s.reply("ended")).get("uitest-ended", {}).get("state", MISSING), "exited")
    s.check("no-server-errors", len(rows(reply.get("errors"))), 0)
    s.check("terminals", sorted(map(str, found)), TERMINALS)
    s.check("attention", found.get("uitest-needs-you", {}).get("attention", MISSING), "question")
    s.check("not-attached", [i for i, t in found.items() if t.get("openTabID")], [])
    # --disconnected holds this app's own running terminals that nobody controls.
    s.check("disconnected", sorted(map(str, terminals(s.reply("disconnected")))), [DISCONNECTED, "uitest-needs-you"])


def refused(s):
    s.check("kind", s.refusal("attach"), "agent-control-off")
    s.check("exit-code", s.text("attach.rc").strip() != "0", True)
    before = layout(s.reply("before"))
    s.check("has-a-tab", len(before["panes"]) > 0, True)
    s.check("nothing-changed", layout(s.reply("after")), before)
    row = terminals(s.reply("remote")).get(DISCONNECTED, {})
    s.check("still-disconnected", row.get("disconnected", MISSING), True)


def attached(s, reply, role, terminal):
    s.check("role", reply.get("role", MISSING), role)
    s.check("terminal", reply.get("terminalID", MISSING), terminal)
    s.check("server", reply.get("server", MISSING), SERVER)
    tab = ident(reply, "tabID")
    s.check("has-tab-id", tab is not MISSING, True, needed=True)
    row = terminals(s.reply("remote")).get(terminal, {})
    s.check("controlled-here", row.get("controlledHere", MISSING), role == "controller")
    s.check("open-tab", row.get("openTabID", MISSING), tab)
    after = s.reply("after")
    s.check("pane", pane_of(after, tab), reply.get("paneID"))
    s.check("shown-title", next((t.get("title") for p in panes(after) for t in rows(p.get("tabs")) if t.get("id") == tab), MISSING), SHOWN_TITLE)
    return tab


def attach(s):
    attached(s, s.reply("attach"), "controller", DISCONNECTED)


def observe(s):
    attached(s, s.reply("attach"), "observer", ELSEWHERE)


def detach(s):
    if (s.root / s.name / "attach.json").exists():
        s.reply("attach")
    old = terminals(s.reply("open")).get(DISCONNECTED, {}).get("openTabID")
    s.check("was-attached", bool(old), True, needed=True)
    s.reply("close")
    s.check("closed-tab", pane_of(s.reply("closed-tabs"), old), "no Pane")
    row = terminals(s.reply("closed")).get(DISCONNECTED, {})
    s.check("listed-disconnected", row.get("disconnected", MISSING), True)
    tab = attached(s, s.reply("last"), "controller", DISCONNECTED)
    s.check("new-tab", tab != old, True)


def off(s):
    for stem in ("servers", "list", "attach"):
        s.check(f"{stem}-kind", s.refusal(stem), "feature-off")
        s.check(f"{stem}-fails", s.text(f"{stem}.rc").strip() != "0", True)
    said = "".join(s.text(f"{stem}.{end}") for stem in ("servers", "list", "attach") for end in ("json", "err"))
    s.check("names-no-server", [name for name in (SERVER, PIN[:16], HOST) if name in said], [])


# --- Scenarios with a real server ----------------------------------------------
#
# The program in the remote terminal prints "loop-1", "loop-2", ... and nothing
# else, one at a time and on request, so what a screen should show is known.

def denied(s, stem, kind):
    s.check(f"{stem}-kind", s.refusal(stem), kind)
    s.check(f"{stem}-fails", s.text(stem + ".rc").strip() != "0", True)


def worked(s, stem):
    """What a command other than `batty` saved, and that it exited 0."""
    s.check(f"{stem}-exit-code", s.text(stem + ".rc").strip(), "0")
    return stem + ".json"


def tabs(tree):
    """Every Tab with its Pane, in order."""
    return [[pane.get("id"), tab.get("id")] for pane in panes(tree) for tab in rows(pane.get("tabs"))]


def logged(s, category, text):
    """What follows `text` in each of the app's log lines about the terminal."""
    lines = [line for line in s.text("events.txt").split("\n") if f":{category}] " in line and text in line]
    return [line.split(text, 1)[1] for line in lines]


def printed(lines):
    return [f"loop-{n}" for n in range(1, lines + 1)]


def shown(lines):
    """Lines without the blanks around them."""
    text = [str(line).rstrip() for line in lines] if isinstance(lines, list) else ["not a list"]
    return [line for line in text if line]


def on_server(s, stem):
    """The ids that Belfry's own CLI lists."""
    file = worked(s, stem)
    text = s.text(file)
    try:
        data = json.loads(text)
    except ValueError:
        raise Unreadable(f"{s.name}/{file} isn't complete JSON") from None
    if not isinstance(data, list):
        raise Unreadable(f"{s.name}/{file} isn't a JSON array")
    return sorted(str(row.get("id")) for row in rows(data))


def screen(s, controller=True):
    """The Tab shows each line once and in order."""
    lines = s.load("said.json").get("lines")
    s.check("screen", shown(s.reply("screen").get("lines")), printed(lines))
    if controller:
        cursor(s, lines)


def cursor(s, lines):
    """The client in control says where its cursor is: one line below the last,
    so nothing on its screen is missing or doubled. It says so only when asked."""
    s.check("cursor-row", s.load("cursor.json").get("row", MISSING), lines + 1)
    s.check("sent-nothing-unasked", s.load("stray.json").get("text", MISSING), "")


def same_tab(s, before, after, remote):
    """Every Tab is where it was, and the one with the terminal controls it."""
    old, new = s.reply(before), s.reply(after)
    s.check("tabs", tabs(new), tabs(old))
    mine = [row for row in rows(s.reply(remote).get("terminals")) if row.get("openTabID")]
    s.check("terminals-in-tabs", len(mine), 1, needed=True)
    s.check("controlled-here", mine[0].get("controlledHere", MISSING), True)
    return mine[0]


def create(s):
    reply = s.reply("open")
    info = s.load("info.json")
    server = Scenario(s.root, "server", {}).load("ready.json")
    ident_ = ident(reply, "terminalID")
    s.check("role", reply.get("role", MISSING), "controller")
    s.check("server", reply.get("server", MISSING), server.get("instance"))
    s.check("same-id-in-shell", info.get("terminal", MISSING), ident_)
    s.check("folder", str(info.get("folder")).endswith("/terminals/first/work"), True)
    s.check("on-server", on_server(s, "on-server"), [ident_])
    row = terminals(s.reply("remote")).get(ident_, {})
    s.check("controlled-here", row.get("controlledHere", MISSING), True)
    s.check("own", row.get("own", MISSING), True)
    s.check("open-tab", row.get("openTabID", MISSING), reply.get("tabID"))
    s.check("pane", pane_of(s.reply("after"), reply.get("tabID")), reply.get("paneID"))
    s.check("output", shown(str(s.reply("output").get("text")).split("\n")), printed(s.load("said.json").get("lines")))
    opened = logged(s, "GatewayStreamRelay", " opening as controller")
    s.check("streams", len(opened), 1, needed=True)
    s.check("takes-requests", " accepts" in opened[0], True)
    screen(s)


def drop(s):
    s.check("second-join", [text.strip() for text in logged(s, "RemoteTerminalBridge", " live as ")], ["controller (append(skip: 0))"])
    away = s.reply("away")
    s.check("away-kinds", [(e.get("error") or {}).get("kind") for e in rows(away.get("errors"))], ["unreachable"])
    same_tab(s, "before", "after", "remote")
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    screen(s)


def half_open(s):
    s.check("noticed", s.load("noticed.json").get("noticed", MISSING), True)
    s.check("app-answers", s.text("ping.rc").strip(), "0")
    same_tab(s, "before", "after", "remote")
    screen(s)


def relaunch(s):
    row = same_tab(s, "before", "after", "remote")
    s.check("same-terminal", row.get("id", MISSING), s.load("info.json").get("terminal"))
    s.check("shell-alive", s.load("shell.json").get("alive", MISSING), True)
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    lines = s.load("said.json").get("lines")
    s.check("output", shown(str(s.reply("output").get("text")).split("\n")), printed(lines))
    cursor(s, lines)


def child(s):
    ids = s.load("ids.json")
    new = ids.get("child")
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    s.check("parent", s.load(worked(s, "on-server")).get("parent", MISSING), ids.get("parent"))
    row = terminals(s.reply("listed")).get(new, {})
    s.check("listed", row.get("state", MISSING), "running")
    s.check("not-own", row.get("own", False), False)
    denied(s, "controller", "not-own-terminal")
    reply = s.reply("attach")
    s.check("role", reply.get("role", MISSING), "observer")
    row = terminals(s.reply("remote")).get(new, {})
    s.check("controlled-here", row.get("controlledHere", MISSING), False)
    s.check("open-tab", row.get("openTabID", MISSING), reply.get("tabID"))
    s.check("pane", pane_of(s.reply("after"), reply.get("tabID")), reply.get("paneID"))
    screen(s, controller=False)
    s.check("closed-tab", s.reply("terminate").get("closedTabID", MISSING), reply.get("tabID"))
    s.check("tab-gone", pane_of(s.reply("left-tabs"), reply.get("tabID")), "no Pane")
    left = terminals(s.reply("left"))
    s.check("only-the-child-ended", [new in left, left.get(ids.get("parent"), {}).get("controlledHere")], [False, True])


def ended(s):
    s.check("tabs", tabs(s.reply("after")), tabs(s.reply("before")))
    mine = [row for row in rows(s.reply("remote").get("terminals")) if row.get("openTabID")]
    s.check("terminals-in-tabs", len(mine), 1, needed=True)
    s.check("state", mine[0].get("state", MISSING), "exited")
    worked(s, "waited")
    s.check("exit-code", mine[0].get("exitCode", MISSING), 7)
    s.check("no-new-terminal", on_server(s, "server-after"), on_server(s, "server-before"))
    s.reply("close")
    s.check("forgotten-when-closed", mine[0].get("id") in on_server(s, "forgotten"), False)


def server_gone(s):
    s.check("app-answers", s.text("ping.rc").strip(), "0")
    remote = s.reply("remote")
    s.check("kinds", [(e.get("error") or {}).get("kind") for e in rows(remote.get("errors"))], ["unreachable"])
    s.check("no-terminals", len(rows(remote.get("terminals"))), 0)
    s.check("tabs", tabs(s.reply("after")), tabs(s.reply("before")))
    s.check("server-left", s.load("left.json"), {"home": False, "shell": False})


def view_only(s):
    s.check("permissions", s.load("ready.json").get("permissions", MISSING), ["observeOthers", "observeLocal"])
    made = s.load(worked(s, "created")).get("id")
    row = terminals(s.reply("listed")).get(made, {})
    s.check("not-own", [row.get("state"), row.get("own", False)], ["running", False])
    denied(s, "open", "cant-create")
    s.check("nothing-made", on_server(s, "on-server"), [made])
    s.check("create-denied", [r.get("createDenied") for r in rows(s.reply("servers").get("servers"))], [True])
    denied(s, "controller", "not-own-terminal")
    reply = s.reply("attach")
    s.check("role", reply.get("role", MISSING), "observer")
    row = terminals(s.reply("remote")).get(made, {})
    s.check("controlled-here", row.get("controlledHere", MISSING), False)
    s.check("open-tab", row.get("openTabID", MISSING), reply.get("tabID"))
    s.check("pane", pane_of(s.reply("after"), reply.get("tabID")), reply.get("paneID"))
    screen(s, controller=False)


STAND_IN = {"servers": servers, "list": list_, "refused": refused, "attach": attach, "observe": observe, "detach": detach, "off": off}
REAL = {"create": create, "drop": drop, "half-open": half_open, "relaunch": relaunch, "child": child, "ended": ended,
        "server-gone": server_gone, "view-only": view_only}
SCENARIOS = {**STAND_IN, **REAL}
RESTARTS = {"off", "relaunch", "view-only"}


def judge(root, name, overrides, step_error, pid):
    """The scenario's entry for result.json and the app's pid after it."""
    s = Scenario(root, name, overrides)
    error, seconds = step_error, None
    try:
        if error is None:
            meta = s.load("meta.json")
            if meta.get("done") is not True:
                raise Unreadable(f"{name} didn't finish")
            seconds = meta.get("seconds")
            before, after = meta.get("pidBefore"), meta.get("pidAfter")
            if name in RESTARTS:
                s.check("app-before", before, pid)
                state = "not running" if not after else "the same app" if after == before else "restarted"
                s.check("app", state, "restarted")
                pid = after or pid
            else:
                s.check("same-app", [before, after], [pid, pid])
        SCENARIOS[name](s)
    except Stop:
        pass
    except Unreadable as problem:
        error = error or str(problem)
    # A step that stopped is an ERROR, whatever its half-saved files say. Once a
    # check has failed, a file that is missing because of it doesn't hide that.
    broken = any(c["status"] == "failed" for c in s.checks)
    status = "error" if step_error or (error and not broken) else "failed" if broken else "passed"
    entry = {"name": name, "status": status, "seconds": seconds, "checks": s.checks, "evidence": evidence(root, name)}
    if error:
        entry["error"] = error
    return entry, pid


def evidence(root, *names):
    return sorted(str(p.relative_to(root)) for name in names for p in (root / name).rglob("*") if p.is_file() and not p.is_symlink())


def run_checks(root, overrides):
    """What isn't one scenario's: no crash report from the whole run."""
    s = Scenario(root, "collect", overrides)
    try:
        if s.load("meta.json").get("done") is not True:
            raise Unreadable("collect didn't finish")
        s.check("no-crash-report", s.text("crashes.txt").split("\n")[:-1], [])
        return s.checks, None
    except Unreadable as problem:
        return s.checks, str(problem)


def known(text):
    name, _, value = text.partition("=")
    if not name or not _:
        raise argparse.ArgumentTypeError("use NAME=VALUE")
    return name, value


def main(argv):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--results", type=Path, required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--scenarios", required=True)
    p.add_argument("--batty")
    p.add_argument("--belfry")
    p.add_argument("--app", help="the tested app's version and build")
    p.add_argument("--level", choices=("vm", "beta"), default="vm")
    p.add_argument("--belfry-pin")
    p.add_argument("--started-at")
    p.add_argument("--seconds", type=int)
    p.add_argument("--step-error", type=known, action="append", default=[])
    p.add_argument("--error", help="the run stopped before its scenarios; says why")
    p.add_argument("--expect", type=known, action="append", default=[])
    args = p.parse_args(argv)

    asked = [n for n in args.scenarios.split(",") if n]
    unknown = [n for n in asked if n not in SCENARIOS]
    if unknown or not asked:
        p.error(f"unknown scenarios: {unknown}")
    overrides = {}
    for name, value in args.expect:
        try:
            overrides[name] = json.loads(value)
        except ValueError:
            overrides[name] = value
    step_errors = dict(args.step_error)

    here = SCENARIOS if args.level == "vm" else REAL
    not_run = [{"name": n, "why": "not asked for" if n in here else "only in the VM: needs the stand-in"} for n in SCENARIOS if n not in asked]
    not_run += [{"name": n, "why": w} for n, w in LATER]
    entries, checks, problems = [], [], []
    if args.error:
        problems.append(args.error)
        not_run = [{"name": n, "why": "the run stopped before it"} for n in asked] + not_run
    else:
        # Each group starts with a launch of its own, which says the app's pid.
        for step, group in (("launch", STAND_IN), ("server", REAL)):
            names = [n for n in group if n in asked]
            if not names:
                continue
            stopped = step_errors.get(step)
            try:
                if not stopped:
                    pid = Scenario(args.results, step, {}).load("app.json").get("pid")
                    if not pid:
                        raise Unreadable(f"the app had no pid after {step}")
            except Unreadable as problem:
                stopped = str(problem)
            if stopped:
                problems.append(stopped)
                not_run = [{"name": n, "why": f"the step before it stopped: {step}"} for n in names] + not_run
                continue
            for name in names:
                entry, pid = judge(args.results, name, overrides, step_errors.get(name), pid)
                entries.append(entry)
        checks, problem = run_checks(args.results, overrides)
        if step_errors.get("collect") or problem:
            problems.append(step_errors.get("collect") or problem)

    every = [c for e in entries for c in e["checks"]] + checks
    failed = [c for e in entries if e["status"] == "failed" for c in e["checks"] if c["status"] == "failed"]
    failed += [c for c in checks if c["status"] == "failed"]
    problems += [f"{e['name']}: {e['error']}" for e in entries if e["status"] == "error"]
    problems += [f"--expect names no check that ran: {n}" for n in overrides if n not in {c["id"] for c in every}]
    if overrides and not failed and not problems:
        problems.append("every check passed, but --expect changed an expectation")

    known_failures = [c for c in every if c["status"] == "known"]
    left = f"{len(not_run)} not run"
    if known_failures:
        left = f"{len(known_failures)} known failure{'' if len(known_failures) == 1 else 's'}, " + left
    if failed:
        status, code = "failed", 1
        first = failed[0]
        actual = quoted(first["actual"])
        detail = f"{first['id']}: expected {quoted(first['expected'])}, got {actual}"
        if len(failed) > 1:
            detail += f"; {len(failed) - 1} more"
        if problems:
            detail += f"; error in {quoted(problems[0])}"
    elif problems:
        status, code = "error", 2
        detail = quoted(problems[0], 300)[1:-1]
        if len(problems) > 1:
            detail += f"; {len(problems) - 1} more"
    else:
        status, code = "passed", 0
        detail = f"{len(entries)} scenario{'' if len(entries) == 1 else 's'}"

    result = {"schema": 1, "level": args.level, "status": status, "app": args.app, "batty": args.batty, "belfry": args.belfry, "belfryPin": args.belfry_pin,
              "startedAt": args.started_at, "seconds": args.seconds, "scenarios": entries, "checks": checks, "errors": problems, "notRun": not_run}
    if overrides:
        result["overriddenExpectations"] = overrides
    if known_failures:
        result["knownFailures"] = [{"check": c["id"], "issue": c["known"]} for c in known_failures]
    if (args.results / "collect").is_dir():
        result["evidence"] = evidence(args.results, "server", "collect")
    args.out.write_text(json.dumps(result, indent=2) + "\n")

    for entry in entries:
        good = sum(c["status"] == "passed" for c in entry["checks"])
        seconds = "" if entry["seconds"] is None else f", {quoted(entry['seconds'])} s"
        print(f"{entry['status'].upper():7} {entry['name']} ({good} of {len(entry['checks'])} checks{seconds})")
        if "error" in entry:
            print(f"        error: {quoted(entry['error'], 300)}")
        for c in entry["checks"]:
            if c["status"] == "known":
                print(f"        {c['id']}: known failure, {c['known']}")
            if c["status"] == "failed":
                print(f"        {c['id']}: expected {quoted(c['expected'])}, got {quoted(c['actual'])}")
    line = "CHECK REMOTE" if args.level == "vm" else "CHECK REMOTE-BETA"
    print(f"{line}: {status.upper()} ({detail}; {left})")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
