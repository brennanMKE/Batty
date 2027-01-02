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

A scenario that this Belfry can't run says so in its `not-run.txt`. It is listed under
`notRun` with the reason, if the server's own ready line agrees, and never counts as
passed: a run in which nothing else ran is an ERROR.

--expect replaces the expected value of one check, to prove in a real run that
the check can fail. A run with --expect never ends as PASSED.
"""

import argparse
import json
import re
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
KNOWN = {}

LATER = [("never", "needs a click: #1251 part E, in the VM")]
LATER.append(("project-approved", "Batty has a Project's own commands started: needs a click on Run Commands, in the VM"))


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
    def __init__(self, root, name, overrides, level="vm"):
        self.root, self.name, self.overrides, self.level = root, name, overrides, level
        self.checks, self.notes = [], []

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


def server_rows(s, stem):
    """The terminals that Belfry's own CLI lists."""
    file = worked(s, stem)
    text = s.text(file)
    try:
        data = json.loads(text)
    except ValueError:
        raise Unreadable(f"{s.name}/{file} isn't complete JSON") from None
    if not isinstance(data, list):
        raise Unreadable(f"{s.name}/{file} isn't a JSON array")
    return rows(data)


def on_server(s, stem):
    return sorted(str(row.get("id")) for row in server_rows(s, stem))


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
    """The frozen server goes on, and so does the same stream."""
    noticed = s.load("noticed.json")
    s.check("noticed", noticed.get("noticed", MISSING), True)
    s.check("answered", noticed.get("answered", MISSING), True)
    s.check("app-answers", s.text("ping.rc").strip(), "0")
    s.check("same-stream", [len(logged(s, "RemoteTerminalBridge", text)) for text in (" dropped; reconnect", " opening as ")], [0, 0])
    same_tab(s, "before", "after", "remote")
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    screen(s)


def half_open_path(s):
    """Only this connection is dead: it is given up, and a new one goes on where it was."""
    s.check("noticed", len(logged(s, "RemoteTerminalBridge", " server silent")) >= 1, True)
    s.check("dropped", len(logged(s, "RemoteTerminalBridge", " dropped; reconnect")), 1)
    s.check("live-once", [text.split()[0] for text in logged(s, "RemoteTerminalBridge", " live as ")], ["controller"])
    same_tab(s, "before", "after", "remote")
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    screen(s)


def relaunch(s):
    row = same_tab(s, "before", "after", "remote")
    s.check("same-terminal", row.get("id", MISSING), s.load("info.json").get("terminal"))
    s.check("shell-alive", s.load("shell.json").get("alive", MISSING), True)
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    lines = s.load("said.json").get("lines")
    s.check("output", shown(str(s.reply("output").get("text")).split("\n")), printed(lines))
    screen(s)


def relaunch_quick(s):
    """The app that was opened again at once found the helper that served the one before (#1327)."""
    def said(stem):
        return [line.split(":GatewayClient] ", 1)[1] for line in s.text(f"{stem}.txt").split("\n") if ":GatewayClient] " in line]

    def helpers(lines):
        return [found[1] for line in lines if (found := re.match(r"connected to the Remote Terminals helper pid=(\d+) ", line))]

    first, again = helpers(said("helper-first")), said("helper-again")
    s.check("first-helper", len(first), 1, needed=True)
    s.check("attempts", len([line for line in again if line.startswith("connecting to the Remote Terminals helper")]), 1)
    s.check("no-failed-attempt", [line for line in again if "didn't answer" in line or "failed; retrying" in line], [])
    s.check("same-helper", helpers(again), first)
    row = same_tab(s, "before", "after", "remote")
    s.check("same-terminal", row.get("id", MISSING), s.load("info.json").get("terminal"))
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    screen(s)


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


def modes_late(s):
    """A Tab that never saw the program switch to the alternate screen, which the
    server no longer has, draws it there: it leaves nothing behind."""
    for stem in ("editor", "leave"):
        s.check(f"{stem}-done", s.load(f"{stem}.json"), {}, needed=True)
    reply = s.reply("attach")
    s.check("role", reply.get("role", MISSING), "observer")
    s.check("told", len(logged(s, "RemoteTerminalBridge", " modes from the server before the replay")), 1)
    s.check("during", shown(s.reply("during").get("lines")), ["editor-1", "editor-2"])
    s.check("left", shown(s.reply("left").get("lines")), ["loop-4"])
    s.reply("terminated-child")


def control_named(s):
    """Another device takes control of a terminal that a Tab observes, and lets
    go: the server tells the app each time."""
    s.check("role", s.reply("attach").get("role", MISSING), "observer")
    s.check("taken", s.text("holder.txt").split("\n")[0], "controls")
    s.check("told", logged(s, "RemoteTerminalBridge", " the server says who has control: "), ["held", "free"])
    s.reply("terminated-child")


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


def server_back(s):
    s.check("woken-by-answer", len(logged(s, "RemoteTerminalBridge", " the server answered; trying once")) >= 1, True)
    s.check("live-once", [text.split()[0] for text in logged(s, "RemoteTerminalBridge", " live as ")], ["controller"])
    away = s.reply("away")
    s.check("away-kinds", [(e.get("error") or {}).get("kind") for e in rows(away.get("errors"))], ["unreachable"])
    same_tab(s, "before", "after", "remote")
    s.check("on-server", on_server(s, "server-after"), on_server(s, "server-before"))
    screen(s)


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


# --- Requests from the program in the terminal ------------------------------------
#
# `batty` ran inside the remote terminal; the helper saved its exit code, stdout,
# stderr and seconds. The words and codes are those of docs/design/remote-parity.md.

NO_CLIENT = "No Batty controls this terminal."


def inside(s, stem, code=0):
    """What one `batty ... --json` in the terminal printed."""
    ran = s.load(stem + ".json")
    s.check(f"{stem}-exit-code", ran.get("exit", MISSING), code)
    try:
        data = json.loads(ran.get("stdout") or "")
    except (ValueError, TypeError):
        data = None
    s.check(f"{stem}-answers-in-json", isinstance(data, dict), True, needed=True)
    return data


def refused_inside(s, stem, status, code):
    """The helper gives a command 75 s, less than the user's 100, so whatever ended
    didn't wait for the user. How fast it was only says how busy the Mac is."""
    answer = inside(s, stem, code)
    s.check(f"{stem}-status", answer.get("status", MISSING), status)
    return answer


def nobody(s, stem, hint=""):
    s.check(f"{stem}-message", refused_inside(s, stem, "noClient", 3).get("message", MISSING), NO_CLIENT + hint)


def requests_on_server(s, stem):
    """Belfry's own view: who takes requests, and the last ones, oldest first."""
    state = s.load(worked(s, stem)).get("clientRequests")
    s.check(f"{stem}-tells-requests", isinstance(state, dict), True, needed=True)
    return state


def outcome(record):
    return [record.get("stage"), record.get("answer"), record.get("reason")]


# Words that Batty's own answers use. A Session or Tab of the user's can have such a
# name ("Batty"), which then says nothing; its ids and folders still do.
OWN_WORDS = ("Batty on refused `session`. invalid session recorded terminal "
             "Batty hasn't loaded its Background Sets. They load when the user opens Background Sets in Batty on their Mac. "
             "Only this terminal's Session is listed. The user's other Sessions aren't available from here, by any route.")


def leaves(value):
    if isinstance(value, str):
        return [value]
    inner = value.values() if isinstance(value, dict) else value if isinstance(value, list) else []
    return [text for one in inner for text in leaves(one)]


def strings_of_others(tree, tab, own_words, pictures):
    """Ids, names, titles and folders of this Mac that no program on a server may read:
    every other Session's, those of the other Tabs in the asking one, and the asking
    Session's own folder; and the user's own pictures. Texts of up to 3 characters, such as `~`, say nothing."""
    found, words = {i.get("digest") for i in pictures}, {i.get("title") for i in pictures}

    def tabs_of(session):
        return [(pane, one) for pane in panes({"windows": [session]}) for one in rows(pane.get("tabs"))]
    for window in rows(tree.get("windows")):
        found.add(window.get("id"))
        for session in rows(window.get("sessions")):
            inside_ = tabs_of(session)
            mine = tab in [one.get("id") for _, one in inside_]
            if not mine:
                found |= {session.get("id")} | {pane.get("id") for pane, _ in inside_}
                words.add(session.get("name"))
            found.add(session.get("path"))
            for _, one in inside_:
                if one.get("id") != tab:
                    found |= {one.get("id"), one.get("workingDirectory")}
                    words.add(one.get("title"))
    found |= {text for text in words if isinstance(text, str) and not any(text in own for own in own_words)}
    return {text for text in found if isinstance(text, str) and len(text) > 3}


# `batty background list` when the user never opened Background Sets and has no My Images.
NOT_LOADED = ("batty: request failed \u2014 the built-in Background Sets catalog hasn't been loaded yet; "
              "open Background Sets in Batty once to load it")


def pictures_here(s):
    if not s.text("here-backgrounds.json").strip() and [s.text(f"here-backgrounds.{end}").strip() for end in ("rc", "err")] == ["4", NOT_LOADED]:
        return {"images": []}
    return s.reply("here-backgrounds")


def requests(s):
    ids, mac = s.load("ids.json"), s.load("this-mac.json")
    tab = ids.get("tab")
    here = s.reply("here")
    asking = next((x for w in rows(here.get("windows")) for x in rows(w.get("sessions")) if pane_of({"windows": [x]}, tab) != "no Pane"), {})
    front = [w.get("selectedSessionID") for w in rows(here.get("windows"))]
    s.check("another-session-in-front", asking.get("id") is not None and asking.get("id") not in front, True)
    answers = {stem: inside(s, stem) for stem in ("id", "list", "info", "backgrounds", "reminders", "notify")}
    for stem, answer in answers.items():
        s.check(f"{stem}-answered-by", answer.get("answeredBy", MISSING), mac)

    where = {"sessionID": asking.get("id"), "paneID": pane_of(here, tab), "tabID": tab}
    s.check("id", {key: answers["id"].get(key) for key in where}, where)
    s.check("id-server", answers["id"].get("server", MISSING), Scenario(s.root, "server", {}).load("ready.json").get("instance"))
    # About the Batty here, not one on the server.
    status, client = inside(s, "status"), {}
    if isinstance(status.get("client"), dict):
        client = status["client"]
    s.check("status", [status.get("state"), status.get("exitCode"), "status" in status], ["ok", 0, False])
    s.check("status-client", [client.get(key) for key in ("answers", "mac", "app")], [True, mac.get("mac"), mac.get("app")])
    s.check("status-verbs", "session info" in (client.get("verbs") or []), True)
    ping = s.load("ping.json")
    version = str(mac.get("app")).partition("/")[2]
    s.check("ping", [ping.get("exit"), str(ping.get("stdout")).strip()], [0, f"batty: Batty {version} on {mac.get('mac')} takes requests from this terminal"])
    pane = next(p for p in panes({"windows": [asking]}) if p.get("id") == where["paneID"])
    others = len(rows(pane.get("tabs"))) - 1
    for stem in ("list", "info"):
        s.check(f"{stem}-session", answers[stem].get("id", MISSING), where["sessionID"])
        s.check(f"{stem}-panes", [p.get("id") for p in rows(answers[stem].get("panes"))], [p.get("id") for p in panes({"windows": [asking]})])
        s.check(f"{stem}-tabs", [t.get("id") for p in rows(answers[stem].get("panes")) for t in rows(p.get("tabs"))], [tab])
        s.check(f"{stem}-other-tabs", next((p.get("otherTabs") for p in rows(answers[stem].get("panes")) if p.get("id") == where["paneID"]), MISSING), others)

    s.check("list-says-only-this-session", "other Sessions aren't available" in str(answers["list"].get("note")), True)

    # Refused before anything is sent, so the server's list of requests has none for it.
    attach_ = s.load("belfry-attach.json")
    s.check("belfry-attach", [attach_.get("exit"), attach_.get("stdout"), "terminal show <id> --split right" in str(attach_.get("stderr"))], [1, "", True])

    # Batty's own pictures, once Background Sets was opened there; never My Images.
    pictures = pictures_here(s)
    own = sorted(str(i.get("title")) for i in rows(pictures.get("images")) if i.get("set") == "Deep Space" and i.get("source") != "myImages")
    s.check("backgrounds", sorted(str(i.get("title")) for i in rows(answers["backgrounds"].get("images"))), own)
    if not own:
        s.check("backgrounds-note", "hasn't loaded its Background Sets" in str(answers["backgrounds"].get("note")), True)
    s.check("reminders", [r.get("id") for r in rows(answers["reminders"].get("reminders"))],
            [r.get("id") for r in rows(s.reply("here-reminders").get("reminders")) if r.get("sessionID") == where["sessionID"]])

    s.check("notify", {key: answers["notify"].get(key) for key in where}, where)
    s.check("notify-result", answers["notify"].get("result", MISSING), "recorded")
    bell = next((b for b in rows(s.reply("bells").get("entries")) if b.get("id") == answers["notify"].get("bellID")), {})
    s.check("bell", [bell.get("tabID"), bell.get("sessionID")], [tab, where["sessionID"]])
    s.check("bell-text", "Remote loop" in json.dumps(bell) and "from a remote terminal" in json.dumps(bell), True)
    s.reply("cleared")
    s.check("bell-cleared", [b.get("id") for b in rows(s.reply("bells-after").get("entries")) if b.get("tabID") == tab], [])

    other, nowhere = refused_inside(s, "other", "invalid", 4), refused_inside(s, "nowhere", "invalid", 4)
    s.check("another-session-is-no-session", other, nowhere)
    tab_title = next((t.get("title") for p in panes({"windows": [asking]}) for t in rows(p.get("tabs")) if t.get("id") == tab), None)
    own_words = [OWN_WORDS, *leaves([mac, own, asking.get("name"), tab_title, answers["id"].get("server"), client.get("verbs")])]
    secret = strings_of_others(here, tab, own_words, [i for i in rows(pictures.get("images")) if i.get("source") == "myImages"])
    secret |= {ids.get("folder"), ids.get("otherTab")}
    s.check("knows-what-to-look-for", ids.get("folder") in json.dumps(here) and ids.get("otherTab") in json.dumps(here), True)
    # Values only, since a key such as `title` can be a name too. The terminal's own
    # folder is the server's, and can lie below a folder of this Mac.
    raw = [s.load(f"{stem}.json") for stem in (*answers, "status", "other", "nowhere")]
    said = [text for one in raw for text in (*leaves(json.loads(one["stdout"])), str(one.get("stderr")).replace("\\/", "/"))]
    said = [text.replace(ids.get("work") or "no folder", "") for text in said]
    s.check("tells-nothing-of-others", sorted(text for text in secret if text and any(text in one for one in said)), [])

    state = requests_on_server(s, "server")
    s.check("server-controller", ["batty/1" in ((state.get("controller") or {}).get("accepts") or []), (state.get("controller") or {}).get("app")], [True, mac.get("app")])
    # The last eight of ten.
    s.check("server-saw", [[r.get("kind"), *outcome(r)] for r in rows(state.get("requests"))], [["batty/1", "answered", "done", None]] * 8)
    s.reply("close")
    after = s.reply("after")
    s.check("second-session-closed", pane_of(after, ids.get("otherTab")), "no Pane")
    s.check("sessions-after", sorted(str(x.get("id")) for w in rows(after.get("windows")) for x in rows(w.get("sessions"))),
            sorted(str(x.get("id")) for w in rows(here.get("windows")) for x in rows(w.get("sessions")) if Path(str(x.get("path"))).name != ids.get("folder")))


# What the scenario asked for, as `list --json` has it: name, muted, a Reminder, terminal opacity.
CHANGED = ["Loop Session", True, True, 80]
EDITS = ("renamed", "look", "titled", "background", "muted", "reminded", "cancelled", "unmuted", "background-reset", "title-reset", "look-reset", "name-reset")


def session_state(session):
    background = session.get("background") or {}
    return [session.get("name"), session.get("muted", False), bool(session.get("reminder")), background.get("ownTerminalOpacity")]


def reset_names(tree, session):
    """What `session rename --reset` may leave: the name of the Session's folder on this Mac, or
    `Session N` when it has none or it is no project folder (`WindowRuntime.clearSessionName`)."""
    for window in rows(tree.get("windows")):
        for number, one in enumerate(rows(window.get("sessions")), 1):
            if one.get("id") == session:
                return [name for name in (Path(str(one.get("path") or "")).name, f"Session {number}") if name]
    return []


def session_states(tree, but):
    return {str(one.get("id")): session_state(one) for w in rows(tree.get("windows")) for one in rows(w.get("sessions")) if one.get("id") != but}


def tab_title(tree, tab):
    return next((t.get("title") for p in panes(tree) for t in rows(p.get("tabs")) if t.get("id") == tab), MISSING)


def changes(s):
    ids = s.load("ids.json")
    session, tab = ids.get("session"), ids.get("tab")
    before = s.reply("before")
    own = next(iter(inside_session(before, session)), {})
    s.check("plain-before", [session_state(own)[1:], own.get("name") == CHANGED[0]], [[False, False, None], False], needed=True)

    def edited(stem, changed=True):
        # An app that still asks answers `waiting`, and the scenario stopped there.
        answer = inside(s, stem)
        s.check(f"{stem}-changed", answer.get("changed", MISSING), changed, needed=True)
        return answer
    for stem in EDITS[:6]:
        answer = edited(stem)
        if stem == "look":
            s.check("look-says", [answer.get(key) for key in ("color", "symbol", "themeDark", "themeLight")], ["teal", "music", "Nord", "Nord"])
            edited("look-again", False)
    during = s.reply("during")
    s.check("session", session_state(next(iter(inside_session(during, session)), {})), CHANGED)
    s.check("tab-title", tab_title(during, tab), "Loop Tab")
    s.check("other-sessions", session_states(during, session), session_states(before, session))
    reminder = (inside(s, "reminded").get("reminder") or {}).get("id")
    s.check("reminder-listed", [[r.get("id"), r.get("note")] for r in rows(inside(s, "reminders").get("reminders"))], [[reminder, "Loop Reminder"]])
    for stem in EDITS[6:]:
        edited(stem)
        if stem == "look-reset":
            edited("look-reset-again", False)

    # Belfry lists the last eight: seven when half of them were made, then the other eight.
    for stem, count in (("server-half", 7), ("server", 8)):
        s.check(f"{stem}-saw", [outcome(r) for r in rows(requests_on_server(s, stem).get("requests"))], [["answered", "done", None]] * count)
    after = s.reply("after")
    end = next(iter(inside_session(after, session)), {})
    s.check("name-after", end.get("name", MISSING) in reset_names(after, session), True)
    s.check("session-after", session_state(end)[1:], session_state(own)[1:])
    s.check("tab-title-after", tab_title(after, tab), tab_title(before, tab))
    s.check("other-sessions-after", session_states(after, session), session_states(before, session))
    nothing_opened(s, "during", "after")
    seen = [b.get("id") for b in rows(s.reply("bells-before").get("entries"))]
    s.check("no-bell", [b.get("id") for b in rows(s.reply("bells").get("entries")) if b.get("sessionID") == session and b.get("id") not in seen], [])
    for stem in ("close", "terminated", "close-front"):
        s.reply(stem)


def place(project):
    """Where a Project of `project list` opens: its folder, and nothing of a server (#1349)."""
    return [project.get("opensOn"), project.get("remote"), str(project.get("rootPath")).removeprefix("/private")]


def project_save(s):
    ids = s.load("ids.json")
    session, tab, name = ids.get("session"), ids.get("tab"), ids.get("project")

    def refused(stem, status, says=None):
        answer = refused_inside(s, stem, status, 4)
        if says:
            s.check(f"{stem}-says", says in str(answer.get("message")), True)
        s.check(f"{stem}-names-no-place", "/" in str(answer.get("message", "")).replace("Batty/", ""), False)

    def projects_in(stem):
        return rows(s.reply(stem).get("projects"))
    before = s.reply("before")
    # What this is a test of: a program without a shell, whose terminal reported no folder (#1350).
    asking = [p for one in panes(before) for p in rows(one.get("tabs")) if p.get("id") == tab]
    s.check("no-folder-reported", [p.get("workingDirectory") for p in asking], [None], needed=True)
    # An app that still asks answers `waiting`, and the scenario stopped there.
    s.check("mixed-at-once", s.load("mixed.json").get("exit", MISSING) != 12, True, needed=True)
    folder = str(ids.get("folder")).removeprefix("/private")
    # The Tab of this Mac is left out, and nothing is told of it but the count.
    mixed = inside(s, "mixed")
    s.check("mixed-says", [mixed.get(key) for key in ("created", "changed", "name")], [True, True, ids.get("mixed")], needed=True)
    warnings = mixed.get("warnings") if isinstance(mixed.get("warnings"), list) else []
    s.check("mixed-warns", [len(warnings), str(warnings[:1]).count("1 Tab of this Session isn't on"), "doesn't belong to the new Project" in str(warnings)], [1, 1, True])
    mine = next((p.get("title") for one in panes(before) for p in rows(one.get("tabs")) if p.get("id") == ids.get("frontTab")), None)
    s.check("mixed-names-no-place", [part for part in ("/", str(mine), str(ids.get("frontTab"))) if part in str(warnings)], [])
    old = [one.get("id") for one in projects_in("projects-before")]
    first = [p for p in projects_in("projects-mixed") if p.get("id") not in old]
    s.check("one-mixed-project", [p.get("name") for p in first], [ids.get("mixed")], needed=True)
    s.check("mixed-folder", place(first[0]), [None, None, folder])
    s.check("mixed-has-one-tab", [first[0].get("paneCount"), (first[0].get("look") or {}).get("tabCount")], [1, 1])
    s.check("mixed-is-not-open", first[0].get("isOpen"), False)
    s.check("session-unchanged", [inside_session(s.reply("mixed-list"), session), tab_ids(s.reply("mixed-list"))], [inside_session(before, session), tab_ids(before)])
    s.reply("close-front")
    created = inside(s, "created")
    s.check("created-says", [created.get(key) for key in ("created", "changed", "name", "color", "symbolName")], [True, True, name, "amber", "envelope.fill"], needed=True)
    known = projects_in("projects-mixed")
    new = [p for p in projects_in("projects-created") if p.get("id") not in [one.get("id") for one in known]]
    s.check("one-new-project", [p.get("name") for p in new], [name], needed=True)
    s.check("folder", place(new[0]), [None, None, folder])
    s.check("known-on-the-server", sorted(p.get("name") for p in rows(inside(s, "known").get("projects")) if p.get("name") in (name, ids.get("mixed"))), sorted([name, ids.get("mixed")]))
    s.check("not-shared", new[0].get("shared") or False, False)
    refused("taken", "failed", "a Project with that name exists; nothing was saved")
    edited = inside(s, "edited")
    s.check("edited-says", [edited.get(key) for key in ("created", "changed", "color")], [False, True, "teal"])
    s.check("edited-folder", str(edited.get("rootPath")).removeprefix("/private"), f"{folder}/moved")
    s.check("edited-again-changed", inside(s, "edited-again").get("changed", MISSING), False)
    symbol = "point.3.filled.connected.trianglepath.dotted"
    changed = inside(s, "symbol")
    s.check("symbol-in-time", s.load("symbol.json").get("seconds", 99) <= 5, True)
    s.check("symbol-says", [changed.get(key) for key in ("created", "changed", "symbolName")], [False, True, symbol])
    s.check("symbol-shown", inside(s, "symbol-shown").get("symbol", MISSING), symbol)
    refused("stranger", "invalid", "can only edit the Project that its own Session belongs to")

    after = projects_in("projects-after")
    s.check("still-one-project", [p.get("id") for p in after if p.get("id") not in [one.get("id") for one in known]], [new[0].get("id")])
    s.check("other-projects", [p for p in after if p.get("id") != new[0].get("id")], known)
    s.check("saved-look", next(((p.get("look") or {}).get("color") for p in after if p.get("id") == new[0].get("id")), MISSING), "teal")
    s.check("saved-symbol", next(((p.get("look") or {}).get("symbolName") for p in after if p.get("id") == new[0].get("id")), MISSING), symbol)
    s.check("saved-folder", [place(p) for p in after if p.get("id") == new[0].get("id")], [[None, None, f"{folder}/moved"]])
    # The last eight of nine.
    s.check("server-saw", [outcome(r) for r in rows(requests_on_server(s, "server").get("requests"))], [["answered", "done", None]] * 8)
    end = s.reply("after")
    s.check("session-has-its-name", [one.get("name") for one in inside_session(end, session)], [name])
    s.check("other-sessions", session_states(end, session), session_states(before, session))
    s.check("tabs", tab_ids(end), sorted(t for t in tab_ids(before) if t != ids.get("frontTab")))
    seen = [b.get("id") for b in rows(s.reply("bells-before").get("entries"))]
    s.check("no-bell", [b.get("id") for b in bells_of(s, "bells", tab) if b.get("id") not in seen], [])
    for stem in ("close", "terminated"):
        s.reply(stem)


def no_client(s):
    s.check("shown", inside(s, "shown").get("tabID", MISSING), s.reply("open").get("tabID"))
    s.reply("close")
    nobody(s, "unshown")
    status = inside(s, "unshown-status", 3)
    s.check("unshown-status-says-why", [status.get("state"), status.get("exitCode"), status.get("message")], ["noClient", 3, f"batty: {NO_CLIENT}"])
    ping = s.load("unshown-ping.json")
    s.check("unshown-ping", [ping.get("exit"), ping.get("stdout"), str(ping.get("stderr")).strip()], [3, "", f"batty: {NO_CLIENT}"])
    s.check("role", s.reply("attach").get("role", MISSING), "observer")
    nobody(s, "observed")
    nobody(s, "observed-change")
    state = requests_on_server(s, "server")
    s.check("server-controller", (state.get("controller") or {}).get("controlled", MISSING), False)
    s.check("server-saw", [outcome(r) for r in rows(state.get("requests"))], [["answered", "done", None]] + [["notSent", "noClient", None]] * 5)
    s.reply("close-observer")
    s.check("back", inside(s, "back").get("tabID", MISSING), s.reply("again").get("tabID"))
    s.reply("close-again")
    s.reply("terminated")


def close_keeps(s):
    """`tab close` and `session close` on a terminal that is the user's alone (#1331)."""
    ids, attached_ = s.load("ids.json"), s.reply("attach").get("tabID")
    before = s.load(worked(s, "server-before"))
    s.check("controlled", bool(before.get("controller")), True)
    s.reply("close")
    s.check("shown-again", pane_of(s.reply("attached"), attached_) != "no Pane", True, needed=True)
    s.reply("session-closed")
    after = s.reply("after")
    s.check("tabs-closed", [pane_of(after, tab) for tab in (ids.get("tab"), attached_, ids.get("frontTab"))], ["no Pane"] * 3)
    for stem in ("closed", "left"):
        row = terminals(s.reply(stem)).get(ids.get("terminal"), {})
        s.check(f"{stem}-runs", [row.get("state"), row.get("openTabID")], ["running", None])
        s.check(f"{stem}-same-process", s.load(worked(s, f"server-{stem}")).get("pid"), before.get("pid", MISSING))
    # The Tab's log is there, and says nothing of an end.
    s.check("logged", len(logged(s, "RemoteTerminalBridge", " live as controller")) >= 2, True, needed=True)
    s.check("no-end-sent", len(logged(s, "RemoteTerminalBridge", " terminate")), 0)
    s.reply("terminated")


def child_request(s):
    ids = s.load("ids.json")
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    nobody(s, "unshown")
    s.check("role", s.reply("attach").get("role", MISSING), "observer")
    nobody(s, "observed")
    state = requests_on_server(s, "server")
    s.check("server-saw", [outcome(r) for r in rows(state.get("requests"))], [["notSent", "noClient", None]] * 2)
    s.check("parent", inside(s, "parent").get("tabID", MISSING), ids.get("parentTab"))
    s.reply("terminate")


def tab_ids(tree):
    return sorted(str(t.get("id")) for p in panes(tree) for t in rows(p.get("tabs")))


def fronts(tree):
    return [w.get("selectedSessionID") for w in rows(tree.get("windows"))]


def nothing_opened(s, *stems):
    """No new Tab or Pane, and the same Session in front."""
    before = s.reply("before")
    for stem in stems:
        now = s.reply(stem)
        s.check(f"{stem}-tabs", tab_ids(now), tab_ids(before))
        s.check(f"{stem}-panes", [p.get("id") for p in panes(now)], [p.get("id") for p in panes(before)])
        s.check(f"{stem}-front", fronts(now), fronts(before))


def bells_of(s, stem, tab):
    return [b for b in rows(s.reply(stem).get("entries")) if b.get("tabID") == tab]


# Batty has one text for both; `batty` finds out on the server which it is.
NOT_THERE = "there is no terminal with that id on this server"


def front_of(tree):
    """The Pane and the Tab that the user looks at and types into, of each Window."""
    found = []
    for window in rows(tree.get("windows")):
        session = next((one for one in rows(window.get("sessions")) if one.get("id") == window.get("selectedSessionID")), {})
        found += [[p.get("id"), p.get("activeTabID"), bool(p.get("isHidden"))] for p in panes({"windows": [{"sessions": [session]}]}) if p.get("isFocused")]
    return found


SHOW_LIMIT = 3  # seconds, with the start of `batty`: what the user expects


def front_changed(s, name, before, during, pane):
    """Another Session was in front, and now it is the one with that Pane."""
    home = [one.get("id") for w in rows(during.get("windows")) for one in rows(w.get("sessions"))
            if pane in [p.get("id") for p in panes({"windows": [{"sessions": [one]}]})]]
    s.check(name, [fronts(before) != fronts(during), fronts(during)], [True, home])


def terminal_show_front(s):
    """`terminal show` brings the terminal in front of a Session of this Mac."""
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    ids = s.load("ids.json")
    pane = pane_of(s.reply("before"), ids.get("tab"))
    s.check("asking-tab-has-a-pane", pane != "no Pane", True)
    s.check("behind-before", pane not in [one[0] for one in front_of(s.reply("before"))], True)
    entry = (rows(inside(s, "shown").get("terminals")) or [{}])[0]
    new = ident(entry, "tabID")
    s.check("opened", [entry.get(k) for k in ("terminalID", "state", "paneID", "role", "focused")], [ids.get("child"), "opened", pane, "controller", True], needed=True)
    s.check("in-front", front_of(s.reply("during")), [[pane, new, False]])
    front_changed(s, "front-session", s.reply("before"), s.reply("during"), pane)
    row = terminals(s.reply("during-remote")).get(ids.get("child"), {})
    s.check("controlled-here", [row.get("state"), row.get("controlledHere"), row.get("openTabID")], ["running", True, new])
    cursor(s, 2)
    s.check("behind-again", pane not in [one[0] for one in front_of(s.reply("again-before"))], True)
    entry = (rows(inside(s, "again").get("terminals")) or [{}])[0]
    s.check("again-says", [entry.get(k) for k in ("state", "tabID", "focused")], ["shown", new, True])
    s.check("again-in-front", front_of(s.reply("again-during")), [[pane, new, False]])
    front_changed(s, "again-front-session", s.reply("again-before"), s.reply("again-during"), pane)
    s.check("again-tabs", tab_ids(s.reply("again-during")), tab_ids(s.reply("again-before")))
    for stem in ("shown", "again"):
        took = s.load(f"{stem}.json").get("seconds")
        s.check(f"{stem}-in-time", isinstance(took, (int, float)) and took <= SHOW_LIMIT or f"{took} s", True)
    s.check("asked-nobody", [b for tab in (ids.get("tab"), new) for b in bells_of(s, "bells", tab)], [])
    for stem in ("close-front", "close-earlier", "close-child", "terminated-child", "terminated"):
        s.reply(stem)


def show(s):
    """`terminal show` opens at once, beside the asking Tab, brings it to the front and asks nobody."""
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    ids = s.load("ids.json")
    unknown = refused_inside(s, "unknown", "failed", 4)
    s.check("unknown-says", NOT_THERE in str(unknown.get("message")), True)
    pane = pane_of(s.reply("before"), ids.get("tab"))
    s.check("asking-tab-has-a-pane", pane != "no Pane", True)
    own = {"terminalID": ids.get("terminal"), "state": "shown", "tabID": ids.get("tab"), "paneID": pane, "role": "controller"}
    in_front = {**own, "focused": True}
    itself = inside(s, "itself")
    s.check("shown-already", [itself.get("changed"), itself.get("terminals")], [False, [in_front]])
    nobody(s, "child-itself", " Ask the user to open this terminal in Batty, or to take control of it there.")
    none = str(refused_inside(s, "none-left", "failed", 4).get("message"))
    s.check("none-left-names-both", [f"no-such-terminal-{n}: {NOT_THERE}" in none for n in (1, 2)], [True, True])
    # The same id twice is one entry.
    partly = inside(s, "partly", 14)
    s.check("partly-says", [partly.get("changed"), partly.get("terminals")],
            [False, [in_front, {"terminalID": "no-such-terminal", "state": "notShown", "reason": "notListed", "message": NOT_THERE}]])
    many = s.load("too-many.json")
    s.check("too-many-exit-code", many.get("exit", MISSING), 1)
    s.check("too-many-says", [many.get("stdout"), "at most 8 terminals at a time" in str(many.get("stderr"))], ["", True])
    sent = [[r.get("id") for r in rows(requests_on_server(s, f"too-many-{end}").get("requests"))] for end in ("before", "after")]
    s.check("too-many-server-tells", len(sent[0]) > 0, True)
    s.check("too-many-not-sent", sent[1], sent[0])
    nothing_opened(s, "quiet")

    shown_ = inside(s, "shown")
    entry = (rows(shown_.get("terminals")) or [{}])[0]
    new = ident(entry, "tabID")
    s.check("opened-has-tab-id", new is not MISSING, True, needed=True)
    s.check("opened", [shown_.get("changed"), shown_.get("terminals")],
            [True, [{"terminalID": ids.get("child"), "state": "opened", "tabID": new, "paneID": pane, "role": "controller", "focused": True}]])
    before, during = s.reply("before"), s.reply("during")
    s.check("one-new-tab", tab_ids(during), sorted([*tab_ids(before), new]))
    s.check("no-new-pane", [p.get("id") for p in panes(during)], [p.get("id") for p in panes(before)])
    home = next((p for p in panes(during) if p.get("id") == pane), {})
    order = [t.get("id") for t in rows(home.get("tabs"))]
    s.check("right-after-the-asking-one", order[order.index(ids.get("tab")) + 1:][:1] if ids.get("tab") in order else MISSING, [new])
    s.check("in-front", front_of(during), [[pane, new, False]])
    row = terminals(s.reply("during-remote")).get(ids.get("child"), {})
    s.check("controlled-here", [row.get("state"), row.get("controlledHere"), row.get("openTabID")], ["running", True, new])
    again = inside(s, "again")
    s.check("again-says", [again.get("changed"), [[t.get("state"), t.get("tabID")] for t in rows(again.get("terminals"))]], [False, [["shown", new]]])
    s.check("again-tabs", tab_ids(s.reply("again-list")), tab_ids(during))
    s.reply("close-child")

    several = inside(s, "several", 14)
    found = rows(several.get("terminals"))
    s.check("several-says", [several.get("changed"), [[t.get("terminalID"), t.get("state")] for t in found]],
            [True, [[ids.get("child"), "opened"], ["no-such-terminal", "notShown"], [ids.get("terminal"), "shown"]]], needed=True)
    beside, start, now = found[0].get("tabID"), s.reply("several-before"), s.reply("several-during")
    s.check("several-one-new-tab", tab_ids(now), sorted([*tab_ids(start), str(beside)]))
    s.check("several-one-new-pane", len(panes(now)) - len(panes(start)), 1)
    s.check("several-own-pane", pane_of(now, beside) not in ("no Pane", pane_of(now, ids.get("tab"))), True)
    s.check("several-first-in-front", [front_of(now), [t.get("focused") for t in found]], [[[pane_of(now, beside), beside, False]], [True, None, None]])
    s.check("asked-nobody", [b for tab in (ids.get("tab"), new, beside) for b in bells_of(s, "bells", tab)], [])
    for stem in ("close-several", "terminated-child", "terminated"):
        s.reply(stem)


def pane_output(s, stem, id, state, code, lines):
    """What `pane output` read: the script's own lines, and nothing of Batty's. The user's shell may
    print something of its own before them."""
    read = inside(s, stem)
    printed = read.get("lines")
    said = [line for line in (printed if isinstance(printed, list) else []) if str(line).startswith(("loop-", "Waiting until", "  ./run.sh"))]
    s.check(f"{stem}-says", [*(read.get(k) for k in ("paneID", "state", "exitCode", "truncated")), said], [id, state, code, False, lines])


def split(s):
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    ids = s.load("ids.json")
    made = inside(s, "created")
    s.check("one-id", [made.get(k) for k in ("paneID", "tabID", "terminalID", "created")], [ids.get("split")] * 3 + [True])
    s.check("ran", s.load("ran.json"), {"inFolder": True, "hasTerminal": True})
    row = terminals(s.reply("during-remote")).get(ids.get("split"), {})
    tab = ident(row, "openTabID")
    s.check("controlled-here", [row.get("state"), row.get("controlledHere"), tab is not MISSING], ["running", True, True], needed=True)
    before, during, after = (s.reply(stem) for stem in ("before", "during", "after"))
    s.check("one-new-tab", tab_ids(during), sorted([*tab_ids(before), tab]))
    s.check("one-new-pane", len(panes(during)) - len(panes(before)), 1)
    s.check("own-pane", pane_of(during, tab) not in ("no Pane", pane_of(during, ids.get("tab"))), True)
    homes = [[one.get("id") for w in rows(during.get("windows")) for one in rows(w.get("sessions")) if t in json.dumps(one)] for t in (ids.get("tab"), tab)]
    s.check("same-session", homes[1], homes[0])
    s.check("asked-nobody", [b for t in (ids.get("tab"), tab) for b in bells_of(s, "bells", t)], [])
    s.check("state", inside(s, "running").get("state", MISSING), "running")
    pane_output(s, "output-running", ids.get("split"), "running", None, ["loop-started"])
    refused_inside(s, "output-not-its-own", "notFound", 4)
    refused_inside(s, "still-runs", "running", 4)
    refused_inside(s, "not-its-own", "notFound", 4)
    refused_inside(s, "unknown", "notFound", 4)
    waited = inside(s, "waited", 9)
    s.check("waited-for", [waited.get("waitResult"), waited.get("exitCode")], ["exited", 7])
    ended_ = inside(s, "ended")
    s.check("ended-with", [ended_.get("state"), ended_.get("exitCode")], ["exited", 7])
    pane_output(s, "output-ended", ids.get("split"), "exited", 7, ["loop-started", "loop-ended"])
    s.check("pane-stays", tab_ids(after), tab_ids(during))
    closed = inside(s, "closed")
    s.check("closed", [closed.get(k) for k in ("ended", "closed", "closedTabIDs")], [False, True, [ids.get("split")]])
    left = s.reply("left")
    s.check("pane-gone", [tab_ids(left), [pane.get("id") for pane in panes(left)]], [tab_ids(before), [pane.get("id") for pane in panes(before)]])
    s.reply("terminated-split")
    s.reply("terminated")


def split_wait(s):
    late = inside(s, "timed-out", 10)
    s.check("timed-out-says", [late.get("waitResult"), late.get("exitCode")], ["timedOut", None])
    s.check("still-running", inside(s, "running").get("state", MISSING), "running")
    ids = s.load("ids.json")
    s.check("late-id", late.get("paneID"), ids.get("late"))
    waited = inside(s, "waited", 9)
    s.check("one-id", [waited.get(k) for k in ("paneID", "tabID", "terminalID", "created")], [ids.get("split")] * 3 + [True])
    s.check("waited-for", [waited.get("waitResult"), waited.get("exitCode")], ["exited", 3])
    resumed = inside(s, "late-waited", 9)
    s.check("resumed", [resumed.get("waitResult"), resumed.get("exitCode")], ["exited", 3])
    pane_output(s, "output-running", ids.get("late"), "running", None, ["loop-late-started"])
    pane_output(s, "output-ended", ids.get("late"), "exited", 3, ["loop-late-started", "loop-late-ended"])
    before, during, after = (s.reply(stem) for stem in ("before", "during", "after"))
    new = [ids.get("splitTab"), ids.get("lateTab")]
    s.check("two-new-tabs", tab_ids(during), sorted([*tab_ids(before), *new]))
    s.check("two-new-panes", len(panes(during)) - len(panes(before)), 2)
    homes = {pane_of(during, tab) for tab in (ids.get("tab"), *new)}
    s.check("own-panes", len(homes - {"no Pane"}), 3)
    s.check("panes-stay", [pane_of(after, tab) for tab in new], [pane_of(during, tab) for tab in new])
    s.check("rang-with-the-status", [(b.get("title"), b.get("repeatCount")) for b in bells_of(s, "bells", new[0])], [("run.sh exited 3", 1)])
    s.check("asked-nobody", [b for tab in (ids.get("tab"), new[1]) for b in bells_of(s, "bells", tab)], [])
    for stem in ("close-split", "terminated-split", "close-late", "terminated-late", "close-front", "terminated"):
        s.reply(stem)


def view(s):
    made = inside(s, "created")
    ids = s.load("ids.json")
    s.check("created-one", [made.get("paneID"), made.get("created")], [ids.get("view"), True], needed=True)
    before, during, still = (s.reply(stem) for stem in ("before", "during", "still"))
    of = lambda tree: [pane.get("id") for pane in panes(tree)]
    s.check("one-new-pane", sorted(of(during)), sorted([*of(before), ids.get("view")]))
    shown = next((pane for pane in panes(during) if pane.get("id") == ids.get("view")), {})
    s.check("shows-git-status", [shown.get("kind"), rows(shown.get("tabs"))], ["git-status", []])
    homes = [[one.get("id") for w in rows(during.get("windows")) for one in rows(w.get("sessions")) if t in json.dumps(one)] for t in (ids.get("tab"), ids.get("view"))]
    s.check("same-session", homes[1], homes[0])
    focus = lambda tree: [[pane.get("id") for pane in panes(tree) if pane.get("isFocused")], [w.get("selectedSessionID") for w in rows(tree.get("windows"))]]
    s.check("focus-stays", focus(during), focus(before))
    again = inside(s, "again")
    s.check("unique-finds-it", [again.get("paneID"), again.get("created"), of(still)], [ids.get("view"), False, of(during)])
    s.check("asked-nobody", bells_of(s, "bells", ids.get("tab")), [])
    refused_inside(s, "state", "notFound", 4)
    closed = inside(s, "closed")
    s.check("closed", [closed.get(k) for k in ("ended", "closed")], [False, True])
    left = s.reply("left")
    s.check("view-gone", [of(left), tab_ids(left)], [of(before), tab_ids(before)])
    s.reply("close")
    s.reply("terminated")


def focus(s):
    first, second = inside(s, "first"), inside(s, "second")
    ids = s.load("ids.json")
    s.check("one-id", [first.get("paneID"), second.get("paneID")], [ids.get("first"), ids.get("second")], needed=True)
    refused_inside(s, "unknown", "invalid", 4)
    before, during, hidden, shown, focused = (s.reply(stem) for stem in ("before", "during", "hidden", "shown", "focused"))
    s.reply("during-remote")
    new = [ids.get("firstTab"), ids.get("secondTab")]
    s.check("two-new-tabs", tab_ids(during), sorted([*tab_ids(before), *new]))
    homes = [pane_of(during, tab) for tab in new]
    s.check("own-panes", len({*homes, pane_of(during, ids.get("tab"))} - {"no Pane"}), 3)

    def splits(node):
        """The Tabs of each split of two Panes."""
        if isinstance(node, list):
            return [one for child in node for one in splits(child)]
        if not isinstance(node, dict):
            return []
        halves = node.get("split")
        if isinstance(halves, dict) and all("leaf" in (halves.get(k) or {}) for k in ("left", "right")):
            return [tab_ids({"windows": [{"sessions": [{"root": node}]}]})]
        return [one for child in node.values() for one in splits(child)]

    s.check("second-beside-first", sorted(new) in splits(during), True)
    quiet = lambda stem: [s.load(f"{stem}.json").get(k) for k in ("exit", "stdout")]
    unseen = lambda tree: [pane.get("id") for pane in panes(tree) if pane.get("isHidden")]
    s.check("hide-answer", quiet("hide"), [0, ""])
    s.check("hidden", unseen(hidden), [homes[0]])
    s.check("show-answer", quiet("show"), [0, ""])
    s.check("shown", unseen(shown), [])
    in_front = lambda tree: [[pane.get("id") for pane in panes(tree) if pane.get("isFocused")], [w.get("selectedSessionID") for w in rows(tree.get("windows"))]]
    s.check("showing-moves-no-focus", in_front(shown), in_front(hidden))
    answer = s.load("focus.json")
    if answer.get("exit") == 0:
        s.check("focus-moved", homes[0] in in_front(focused)[0], True)
    else:
        s.check("focus-refused", [answer.get("exit"), "notify --title" in str(answer.get("stderr"))], [4, True])
        s.check("focus-stays", in_front(focused), in_front(shown))
    s.check("unknown-pane", s.load("focus-unknown.json").get("exit"), 4)
    s.check("asked-nobody", [b for tab in (ids.get("tab"), *new) for b in bells_of(s, "bells", tab)], [])
    for stem in ("closed-second", "closed-first"):
        s.check(stem, inside(s, stem).get("closed"), True)
    s.check("panes-gone", tab_ids(s.reply("left")), tab_ids(before))
    s.reply("close")
    s.reply("terminated")


def dev_servers(s):
    ids = s.load("ids.json")
    mine = [ids.get("served"), ids.get("started")]
    for stem, id_, port, kind in (("served", mine[0], ids.get("servePort"), "static"), ("started", mine[1], ids.get("port"), "terminal")):
        made = inside(s, stem)
        s.check(f"{stem}-one-id", [made.get(k) for k in ("serverID", "terminalPaneID", "port", "kind")], [id_, id_, port, kind], needed=True)
        s.check(f"{stem}-listens", [made.get("state"), made.get("waitResult")], ["listening", "listening"])
        s.check(f"{stem}-shares-nothing", [made.get("pageURL", MISSING), made.get("opened"), "tailnetURL" in made], [None, False, False])
        s.check(f"{stem}-page", s.load(f"page-{stem}.json"), {"answers": True, "isOurs": True})
        stopped = inside(s, f"stopped-{stem}")
        s.check(f"{stem}-stopped", [stopped.get("serverID"), stopped.get("state"), stopped.get("closedPaneIDs")], [id_, "stopped", [id_]])
        s.check(f"{stem}-port-is-free", s.load(f"gone-{stem}.json"), {"answers": False, "isOurs": False})
    s.check("nothing-outside-the-folder", s.load("outside.json").get("status"), "403")
    again = inside(s, "again")
    s.check("the-same-server-again", [again.get("serverID"), again.get("reused")], [mine[0], True])
    taken = refused_inside(s, "taken", "portInUse", 4)
    s.check("taken-names-its-server", str(mine[1]) in str(taken.get("message")), True)
    found = lambda stem: {one.get("serverID"): [one.get("port"), one.get("state")] for one in rows(inside(s, stem).get("servers")) if one.get("serverID") in mine and one.get("state") == "listening"}
    s.check("listed", found("listed"), {mine[0]: [ids.get("servePort"), "listening"], mine[1]: [ids.get("port"), "listening"]})
    s.check("listed-no-more", found("listed-after"), {})
    waited = inside(s, "waited")
    s.check("waited-by-name", [waited.get("waitResult"), (waited.get("server") or {}).get("serverID")], ["listening", mine[1]])
    before, during, left = (s.reply(stem) for stem in ("before", "during", "left"))
    shown = terminals(s.reply("during-remote"))
    s.check("controlled-here", [shown.get(id_, {}).get("controlledHere") for id_ in mine], [True, True])
    s.check("two-new-panes", len(panes(during)) - len(panes(before)), 2)
    s.check("asked-nobody", bells_of(s, "bells", ids.get("tab")), [])
    s.check("panes-gone", [tab_ids(left), len(panes(left))], [tab_ids(before), len(panes(before))])
    s.reply("close")
    s.reply("terminated")


def session_new(s):
    made = inside(s, "created")
    ids = s.load("ids.json")
    s.check("one-id", [made.get(k) for k in ("paneID", "terminalID", "created")], [ids.get("made")] * 2 + [True], needed=True)
    refused = s.load("no-wait.json")
    s.check("no-wait-refused", [refused.get("exit"), "--no-wait" in str(refused.get("stderr"))], [1, True])
    before, during, left = (s.reply(stem) for stem in ("before", "during", "left"))
    of = lambda tree: [[one.get("id") for one in rows(w.get("sessions"))] for w in rows(tree.get("windows"))]
    home = next((n for n, w in enumerate(rows(before.get("windows"))) if ids.get("tab") in tab_ids({"windows": [w]})), 0)
    s.check("last-in-the-asking-window", of(during), [[*one, made.get("sessionID")] if n == home else one for n, one in enumerate(of(before))])
    mine = inside_session(during, made.get("sessionID"))
    s.check("one-tab", tab_ids({"windows": [{"sessions": mine}]}), [ids.get("madeTab")])
    s.check("one-tab-more", tab_ids(during), sorted([*tab_ids(before), ids.get("madeTab")]))
    s.check("controlled-here", terminals(s.reply("during-remote")).get(ids.get("made"), {}).get("controlledHere"), True)
    s.check("in-the-folder", str(s.reply("on-server").get("workingDirectory")).endswith(str(ids.get("folder")).rsplit("/", 1)[-1]), True)
    front = [w.get("selectedSessionID") for w in rows(during.get("windows"))]
    moved = [made.get("sessionID") if n == home else one for n, one in enumerate(fronts(before))]
    s.check("focused-is-true", front, moved if made.get("focused") is True else fronts(before))
    s.check("asked-nobody", [b for tab in (ids.get("tab"), ids.get("madeTab")) for b in bells_of(s, "bells", tab)], [])
    closed = inside(s, "closed")
    # A shell's Pane goes with its shell, so it can be gone before the request to close it arrives.
    # Then there was nothing left to close. A command's Pane stays, so other scenarios don't accept that.
    went = closed.get("ended") is True and not inside_session(left, made.get("sessionID")) and ids.get("madeTab") not in tab_ids(left)
    s.check("closed", closed.get("closed"), False if closed.get("closed") is False and went else True)
    s.check("session-gone", [of(left), tab_ids(left)], [of(before), tab_ids(before)])
    s.reply("close")
    s.reply("terminated")


def closes(s):
    ids = s.load("ids.json")
    s.check("one-id", inside(s, "created").get("paneID"), ids.get("made"), needed=True)
    s.reply("during-remote")
    before, still, after, left = (s.reply(stem) for stem in ("before", "still", "after-own", "left"))
    s.check("beside-a-local-tab", bool(ids.get("home")), True, needed=True)
    local, unknown = (refused_inside(s, stem, "notFound", 4) for stem in ("local", "unknown"))
    s.check("a-local-tab-reads-as-unknown", local, unknown)
    mixed = refused_inside(s, "mixed", "failed", 4)
    s.check("says-why", "also has other Tabs" in str(mixed.get("message")), True)
    s.check("nothing-closed", tab_ids(still), tab_ids(before))
    running = lambda stem: "running" in str(s.reply(stem).get("state"))
    # The new Tab gets the focus or not, depending on where the user types. Behind it the asking one can go.
    behind = ids.get("tab") not in [p.get("activeTabID") for p in panes(still)]
    if behind:
        own = inside(s, "own")
        s.check("own-only-disconnects", [own.get(k) for k in ("closed", "ended", "tabID")], [True, False, ids.get("tab")])
        gone = ids.get("tab")
    else:
        own = refused_inside(s, "own", "failed", 4)
        s.check("typing-stays", "another computer" in str(own.get("message")), True)
        s.check("own-stays", tab_ids(after), tab_ids(before))
        other = inside(s, "other")
        s.check("other-only-disconnects", [other.get(k) for k in ("closed", "ended", "tabID")], [True, False, ids.get("madeTab")])
        s.check("other-runs-on", running("other-on-server"), True)
        gone = ids.get("madeTab")
    s.check("own-runs-on", running("own-on-server"), True)
    s.check("one-tab-gone", tab_ids(left), [tab for tab in tab_ids(before) if tab != gone])
    s.check("asked-nobody", [b for tab in (ids.get("tab"), ids.get("madeTab")) for b in bells_of(s, "bells", tab)], [])
    s.reply("terminated-made")
    alone = s.load("session-ids.json")
    s.reply("emptied")
    before, left = s.reply("session-before"), s.reply("session-left")
    s.check("alone-in-its-session", tab_ids({"windows": [{"sessions": inside_session(before, alone.get("session"))}]}), [alone.get("tab")], needed=True)
    closed = inside(s, "session-closed")
    s.check("session-only-disconnects", [closed.get(k) for k in ("sessionID", "closedTabIDs", "ended")], [alone.get("session"), [alone.get("tab")], False])
    s.check("session-gone", [tab_ids(left), inside_session(left, alone.get("session"))], [[tab for tab in tab_ids(before) if tab != alone.get("tab")], []])
    s.check("front-stays", fronts(left), fronts(before))
    s.check("session-runs-on", running("session-on-server"), True)
    s.reply("closed-front")
    s.reply("terminated")


def bells(s):
    ids = s.load("ids.json")
    made, tab = ids.get("madeTab"), ids.get("tab")
    s.check("one-id", inside(s, "created").get("paneID"), ids.get("made"), needed=True)
    remote = s.reply("during-remote")
    s.check("rang", inside(s, "notify").get("tabID"), made)
    listed, during = inside(s, "listed"), s.reply("during")
    mine = [b for b in rows(listed.get("entries")) if b.get("tabID") == made]
    s.check("listed", [[b.get("title"), b.get("body"), b.get("seen")] for b in mine], [["Remote loop", "first row", False]])
    home = next((one.get("id") for w in rows(during.get("windows")) for one in rows(w.get("sessions"))
                 if tab in tab_ids({"windows": [{"sessions": [one]}]})), None)
    # Tabs that earlier scenarios left in this Session count too, if they are on the asking terminal's server.
    server = terminals(remote).get(ids.get("terminal"), {}).get("server")
    in_session = tab_ids({"windows": [{"sessions": inside_session(during, home)}]})
    own = [one.get("openTabID") for one in rows(remote.get("terminals")) if server and one.get("server") == server and one.get("openTabID") in in_session]
    s.check("knows-its-own-tabs", [tab in own, made in own], [True, True], needed=True)
    of_session = [b for b in rows(s.reply("all").get("entries")) if b.get("sessionID") == home]
    s.check("only-its-own-tabs", [b.get("tabID") for b in rows(listed.get("entries")) if b.get("tabID") not in own], [])
    s.check("every-row-of-its-tabs", sorted(str(b.get("id")) for b in rows(listed.get("entries"))), sorted(str(b.get("id")) for b in of_session if b.get("tabID") in own))
    s.check("others-are-counted", listed.get("others"), len([b for b in of_session if b.get("tabID") not in own]))
    refused_inside(s, "other-session", "invalid", 4)
    s.check("cleared", inside(s, "cleared").get("marked"), 1)
    unread = lambda stem: sorted(str(b.get("id")) for b in rows(s.reply(stem).get("entries")) if not b.get("seen"))
    s.check("only-that-row-is-read", unread("after-clear"), [one for one in unread("all") if one not in [b.get("id") for b in mine]])
    inside(s, "notify-again")
    before, after = s.reply("before-jump"), s.reply("after-jump")
    answer = s.load("jump.json")
    in_front = lambda tree: sorted(str(p.get("activeTabID")) for p in panes(tree))
    if answer.get("exit") == 0:
        s.check("jumped", [inside(s, "jump").get("tabID"), made in in_front(after)], [made, True])
    else:
        refused_inside(s, "jump", "failed", 4)
        s.check("jump-stays", [in_front(after), fronts(after)], [in_front(before), fronts(before)])
    s.check("closed", inside(s, "closed").get("closed"), True)
    s.reply("close")
    s.reply("terminated")


def tab_new(s):
    front = inside(s, "front")
    back = inside(s, "back")
    ids = s.load("ids.json")
    for made, name in ((front, "front"), (back, "back")):
        s.check(f"{name}-one-id", [made.get(k) for k in ("paneID", "tabID", "terminalID", "created")], [ids.get(name)] * 3 + [True])
    s.check("background-ran-unseen", s.load("ran.json"), {"back": True})
    rows_ = terminals(s.reply("during-remote"))
    s.check("controlled-here", [rows_.get(ids.get(name), {}).get("controlledHere") for name in ("front", "back")], [True, True])
    before, selected, during, after = (s.reply(stem) for stem in ("before", "selected", "during", "after"))
    new = [ids.get("frontTab"), ids.get("backTab")]
    s.check("two-new-tabs", tab_ids(during), sorted([*tab_ids(before), *new]))
    s.check("no-new-pane", [pane.get("id") for pane in panes(during)], [pane.get("id") for pane in panes(before)])
    home = pane_of(during, ids.get("tab"))
    mine = next((pane for pane in panes(during) if pane.get("id") == home), {})
    s.check("last-in-the-asking-pane", [t.get("id") for t in rows(mine.get("tabs"))][-2:], new, needed=True)
    first = next((pane for pane in panes(selected) if pane.get("id") == home), {})
    s.check("first-selected", first.get("activeTabID"), new[0])
    s.check("background-not-selected", mine.get("activeTabID"), new[0])
    s.check("asked-nobody", [b for tab in (ids.get("tab"), *new) for b in bells_of(s, "bells", tab)], [])
    for stem, code in (("front-waited", 5), ("back-waited", 6)):
        waited = inside(s, stem, 9)
        s.check(f"{stem}-for", [waited.get("waitResult"), waited.get("exitCode")], ["exited", code])
    s.check("tabs-stay", tab_ids(after), tab_ids(during))
    closed = inside(s, "closed")
    s.check("closed", [closed.get(k) for k in ("ended", "closed", "closedTabIDs")], [False, True, [ids.get("back")]])
    s.check("tab-gone", tab_ids(s.reply("left")), sorted([*tab_ids(before), new[0]]))
    for stem in ("close-front", "terminated-front", "terminated-back", "terminated"):
        s.reply(stem)


ICON = re.compile(r"\] icon: active=(\d+) needsYou=(\d+) disconnected=(\d+) tint=(\w+)\s*$")


def icon_states(s, file):
    """The Remote Terminals button's states, as the app logged them."""
    found = [ICON.search(line) for line in s.text(file).splitlines()]
    return [{"active": int(m[1]), "needsYou": int(m[2]), "disconnected": int(m[3]), "tint": m[4]} for m in found if m]


def asked_and_stopped(s):
    """The button turned the accent color, then was as before. Returns the state before,
    the one in between, and every later one."""
    states = icon_states(s, "icon-before.txt") + icon_states(s, "icon.txt")
    if not states:
        raise Unreadable(f"{s.name}/icon.txt has no state of the button")
    at = next((n for n, state in enumerate(states) if n and state["tint"] == "accent"), len(states))
    before = states[at - 1]
    asking = {**before, "active": before["active"] + 1, "needsYou": before["needsYou"] + 1, "tint": "accent"}
    later = states[at:] + ["never", "never"]
    s.check("accent", later[0], asking, needed=True)
    s.check("plain-again", later[1], before)
    return before, asking, states[at + 2:]


def quiet(s, *stems):
    """Never orange, no new row in the Bell Feed, no new Tab."""
    s.check("never-orange", [state for state in icon_states(s, "icon.txt") if state["tint"] == "warning"], [])
    s.check("no-bell", [b.get("id") for b in rows(s.reply("bells").get("entries"))], [b.get("id") for b in rows(s.reply("bells-before").get("entries"))])
    before = tab_ids(s.reply("before"))
    s.check("no-tab", [tab_ids(s.reply(stem)) for stem in stems], [before] * len(stems))


def says(s, *stems):
    """What the program in the child ran, and that Belfry took it."""
    s.check("created", s.load("created.json").get("exit", MISSING), 0, needed=True)
    for stem in stems:
        s.check(f"{stem}-exit-code", s.load(stem + ".json").get("exit", MISSING), 0, needed=True)


def needs_you(s):
    says(s, "asked", "cleared", "asked-again")
    for stem in ("refresh", "refresh-cleared", "refresh-again", "terminated-child"):
        s.reply(stem)
    row = terminals(s.reply("remote")).get(s.load("ids.json").get("child"), {})
    s.check("child-in-list", [row.get("state"), row.get("attention"), row.get("own", False), bool(row.get("disconnected")), row.get("openTabID")],
            ["running", "question", False, False, None])
    quiet(s, "during", "after")
    before, asking, later = asked_and_stopped(s)
    s.check("ended-is-out", later, [asking, before])


def needs_you_alone(s):
    """Nothing prompted the app: only its own poll can have seen both."""
    says(s, "asked", "cleared")
    s.reply("terminated")
    s.reply("terminated-child")
    quiet(s, "after")
    s.check("nothing-else", asked_and_stopped(s)[2], [])


# --- Tabs that nobody has looked at since a relaunch (#1253) ----------------------

def grid(info):
    return [info.get("columns"), info.get("rows")]


def not_shown(s, ids):
    front = [w.get("selectedSessionID") for w in rows(s.reply("after").get("windows"))]
    s.check("not-selected", [ids.get("front") in front, ids.get("session") in front], [True, False])


def unshown(s):
    ids = s.load("ids.json")
    before, after, later = (s.load(worked(s, f"server-{stem}")) for stem in ("before", "after", "unshown"))
    s.check("controlled", bool(after.get("controller")), True)
    row = terminals(s.reply("remote")).get(ids.get("terminal"), {})
    s.check("controlled-here", [row.get("controlledHere"), row.get("openTabID")], [True, ids.get("tab")])
    s.check("not-resized", grid(later), grid(before))
    s.check("same-process", [later.get("pid"), s.load("shell.json").get("alive")], [before.get("pid"), True])
    not_shown(s, ids)
    s.check("tabs", tabs(s.reply("after")), tabs(s.reply("before")))
    told = s.load("notify.json")
    s.check("answered", told.get("exit", MISSING), 0)
    found = bells_of(s, "bells", ids.get("tab"))
    s.check("bell", ["loop needs you" in json.dumps(row) for row in found if row.get("source") == "osc"], [True])
    s.check("notify", ["nobody looked" in json.dumps(row) for row in found if row.get("source") == "cli"], [True])
    # A Tab without text must not look like a program that printed nothing.
    s.check("early-exit-code", s.text("early.rc").strip(), "4")
    s.check("listens-without-drawing", len(logged(s, "RemoteTerminalBridge", " live as controller (listening)")), 1)
    screen(s)
    s.check("quiet", [row.get("id") for row in bells_of(s, "bells-after", ids.get("tab")) if row.get("id") not in [r.get("id") for r in found]], [])


def unshown_elsewhere(s):
    ids = s.load("ids.json")
    mine = s.load(worked(s, "server-before")).get("controlledBy")
    taken = s.load(worked(s, "taken")).get("controlledBy")
    s.check("taken-by-another", bool(mine) and bool(taken) and mine != taken, True, needed=True)
    for stem in ("server-after", "server-end"):
        s.check(f"{stem}-keeps-control", s.load(worked(s, stem)).get("controlledBy", MISSING), taken)
    # That device's own word covers the time in between.
    s.check("never-lost-control", s.text("holder.txt").split("\n")[:-1], ["controls"])
    s.check("never-asked-for-control", logged(s, "RemoteTerminalBridge", " opening as controller"), [])
    s.check("observes", s.load("server-end.json").get("observerCount", MISSING), 1)
    for stem in ("remote", "shown-remote"):
        row = terminals(s.reply(stem)).get(ids.get("terminal"), {})
        s.check(f"{stem}-controlled-here", row.get("controlledHere", MISSING), False)
        s.check(f"{stem}-open-tab", row.get("openTabID", MISSING), ids.get("tab"))
    not_shown(s, ids)
    s.check("bell", ["loop needs you" in json.dumps(row) for row in bells_of(s, "bells", ids.get("tab")) if row.get("source") == "osc"], [True])


def most_at_once(lines):
    """How many Tabs were opening their first stream at the same time."""
    opening, seen, most = set(), set(), 0
    for line in lines:
        words = line.split()
        tab = words[words.index("tab") + 1] if "tab" in words[:-1] else None
        if " opening as " in line and tab not in seen:
            seen.add(tab)
            opening.add(tab)
        elif " live as " in line or " isn't listening: " in line:
            opening.discard(tab)
        most = max(most, len(opening))
    return len(seen), most


def took(s, stem):
    seconds = s.load(f"{stem}-took.json").get("seconds")
    if type(seconds) not in (int, float):
        raise Unreadable(f"{s.name}/{stem}-took.json has no seconds")
    return seconds


def unshown_ended(s):
    ids = s.load("ids.json")
    row = terminals(s.reply("remote")).get(ids.get("terminal"), {})
    s.check("ended", [row.get("state"), row.get("exitCode")], ["exited", 7], needed=True)
    not_shown(s, ids)
    s.check("tab-is-back", pane_of(s.load("after.json"), ids.get("tab")) != "no Pane", True)
    s.check("shown-exit-code", s.text("show.rc").strip(), "0")
    s.check("selected", ids.get("session") in [w.get("selectedSessionID") for w in rows(s.reply("answer-1").get("windows"))], True)
    s.check("says-it-ended", len(logged(s, "RemoteTerminalBridge", " ended while away code=7")) >= 1, True)
    s.reply("closed")
    s.check("tab-closed", pane_of(s.reply("answer-6"), ids.get("tab")), "no Pane")
    slow = [[stem, seconds] for stem in ("answer-1", "answer-2", "answer-3", "answer-4", "answer-5", "closed", "answer-6") if (seconds := took(s, stem)) > 1]
    if s.level == "vm":
        # Without a display macOS can hold up a frame, and with it the main thread.
        s.notes += [f"{stem} took {seconds} s; judged only on a Mac with a display" for stem, seconds in slow]
        return
    idle = max(took(s, f"idle-{n}") for n in (1, 2, 3))
    if slow and idle > 0.5:
        raise Unreadable(f"this Mac is too busy to judge the answer times: {idle} s before anything was shown")
    s.check("answers-over-1-s", slow, [])


def unshown_many(s):
    ids = s.load("ids.json")
    mine = [row for row in rows(s.reply("remote").get("terminals")) if row.get("openTabID")]
    s.check("terminals-in-tabs", len(mine), 12)
    s.check("controlled", [row.get("id") for row in mine if row.get("controlledHere") is not True], [])
    not_shown(s, ids)
    opened, most = most_at_once(s.text("events.txt").split("\n"))
    s.check("opened", opened, 12)
    s.check("four-at-a-time", most <= 4, True)


# --- A Project that its server keeps running (#1023) -------------------------------
#
# The server's own lists count how often a Project was started: every start makes new
# terminals, and an ended one stays listed until Batty forgets it. The other device's
# programs count their own starts and keep what was typed into them.

TITLES = ["Server", "Tests", "Shell"]


def labelled(found, project):
    return [row for row in found if project in ((row.get("labels") or {}).get("belfry.project"), (row.get("labels") or {}).get("batty.project"))]


class ProjectRuns:
    """One Project of a scenario, as Batty and the server saw it."""

    def __init__(self, s, word):
        self.s, self.id = s, s.load(f"project-{word}.json").get("project")
        s.reply(f"saved-{word}")

    def run(self, stem):
        return self.s.load(worked(self.s, f"{stem}-run"))

    def members(self, stem):
        return sorted(str(slot.get("terminal")) for slot in rows(self.run(stem).get("slots")) if slot.get("terminal"))

    def on_server(self, *stems):
        """Every terminal that the server ever listed for it."""
        return sorted({str(row.get("id")) for stem in stems for row in labelled(server_rows(self.s, f"{stem}-all"), self.id)})

    def starts(self, *stems):
        """How many starts of Batty made them."""
        return len({(row.get("labels") or {}).get("batty.start") for stem in stems for row in labelled(server_rows(self.s, f"{stem}-all"), self.id)} - {None})

    def opened(self, stem, attached):
        """An Open that made a Session. Batty says `attached` when it started nothing."""
        reply = self.s.reply(stem)
        self.s.check(f"{stem}-opened", [reply.get("created"), reply.get("attached", False), reply.get("note")], [True, attached, None])
        return reply

    def names(self, stem):
        """The names of the Tabs in the Session that `stem` opened, Pane by Pane."""
        session = self.s.load(f"{stem}.json").get("sessionID")
        tree = self.s.reply(f"{stem}-list")
        inside_ = [one for w in rows(tree.get("windows")) for one in rows(w.get("sessions")) if one.get("id") == session]
        return [[tab.get("title") for tab in rows(pane.get("tabs"))] for pane in panes({"windows": inside_})]

    def sessions(self, stem):
        """The ids of all Sessions, as the Sidebar has them."""
        return [one.get("id") for w in rows(self.s.reply(stem).get("windows")) for one in rows(w.get("sessions"))]

    def in_tabs(self, stem):
        return [row for row in labelled(rows(self.s.reply(stem).get("terminals")), self.id) if row.get("openTabID")]

    def shown(self, stem, server):
        """One Tab for each terminal of the run, and one terminal in each Tab."""
        found = self.in_tabs(stem)
        self.s.check(f"{stem}-one-tab-each", [sorted(str(row.get("id")) for row in found), len({row.get("openTabID") for row in found})],
                     [self.members(server), len(found)])
        return found

    def started_once(self, open_, remote, server, count=3):
        self.opened(open_, attached=False)
        run = self.run(server)
        self.s.check(f"{server}-runs", [run.get("state"), [slot.get("state") for slot in rows(run.get("slots"))]], ["running", ["running"] * count])
        self.s.check(f"{server}-terminals", [len(self.on_server(server)), self.on_server(server) == self.members(server)], [count, True])
        self.s.check(f"{server}-one-start", self.starts(server), 1)
        self.shown(remote, server)

    def same_run(self, before, *after, ended=0):
        """Nothing was started since, whatever Batty showed."""
        self.s.check("same-run", [self.run(stem).get("id") for stem in after], [self.run(before).get("id")] * len(after))
        self.s.check("nothing-new-on-server", self.on_server(before, *after), self.on_server(before))
        for stem in after:
            self.s.check(f"{stem}-running", [slot.get("state") for slot in rows(self.run(stem).get("slots"))].count("running"), len(self.members(before)) - ended)

    def counted(self, *numbers):
        """Each program of the other device ran once, and nobody typed into it."""
        self.s.check("each-ran-once", [len(self.s.text(f"starts-{n}.txt").split()) for n in (1, 2, 3)], [1, 1, 1])
        self.s.check("nothing-typed", [self.s.load(f"stray-{n}.json").get("text") for n in numbers], [""] * len(numbers))


def project_start(s):
    p = ProjectRuns(s, "start")
    p.opened("here", attached=False)
    s.check("here-names", p.names("here"), [TITLES[:2], TITLES[2:]])
    s.check("here-is-here", [len(p.in_tabs("here-remote")), p.on_server("here")], [0, []])
    s.reply("here-closed")
    folder = str(s.load("project-start.json").get("folder")).removeprefix("/private")
    s.check("saves-no-server", [place(one) for one in rows(s.reply("listed").get("projects")) if str(one.get("id")).lower() == str(p.id).lower()], [[None, None, folder]])
    p.started_once("first", "remote", "server")
    s.check("names", p.names("first"), [TITLES[:2], TITLES[2:]])
    again = s.reply("again")
    s.check("again-focused", [again.get("created"), again.get("attached", False), again.get("sessionID")], [False, False, s.reply("first").get("sessionID")])
    s.reply("closed")
    p.same_run("server", "server-again", "server-closed")


def project_open(s):
    """`project list` and `project open` by a program in a remote terminal."""
    p, ids = ProjectRuns(s, "open"), s.load("ids.json")
    s.reply("saved-private")
    found = rows(inside(s, "listed").get("projects"))
    s.check("listed", [[one.get("name"), str(one.get("folder")).removeprefix("/private"), one.get("isOpen"), one.get("opens")] for one in found if ids.get("project") == one.get("name")],
            [[ids.get("project"), str(ids.get("folder")).removeprefix("/private"), False, True]])
    # The user's Batty Beta has Projects of its own, but none was opened on a server of the run. The run's
    # earlier scenarios opened some there.
    s.check("only-this-servers", [one.get("name") for one in found if one.get("name") == ids.get("private") or not str(one.get("name")).startswith("Remote Loop ")], [])

    def told(answer):
        # `batty` prints ids in upper case; the run notes them in lower case.
        return [str(answer.get("id")).lower(), answer.get("name"), answer.get("created"), isinstance(answer.get("focused"), bool)]
    opens = {"during": inside(s, "first"), "after": inside(s, "second")}
    s.check("first", told(opens["during"]), [str(p.id).lower(), ids.get("project"), True, True])
    s.check("second", told(opens["after"]), [str(p.id).lower(), ids.get("project"), False, True])
    secret, invented = refused_inside(s, "private", "invalid", 4), refused_inside(s, "invented", "invalid", 4)
    s.check("same-refusal", secret, invented)
    s.check("same-text", s.load("private.json").get("stderr", MISSING), s.load("invented.json").get("stderr"))
    printed = {stem: json.dumps([s.load(f"{stem}.json").get(key) for key in ("stdout", "stderr")]) for stem in ("listed", "first", "second", "private", "invented")}
    s.check("names-the-other", [stem for stem, text in printed.items() if str(ids.get("private")) in text], [])
    s.check("names-its-folder", [stem for stem, text in printed.items() if str(ids.get("path")) in text], [])

    before = s.reply("before")
    new = [one for one in p.sessions("during") if one not in p.sessions("before")]
    s.check("one-session", len(new), 1, needed=True)
    s.check("names", p.names("shown"), [TITLES[:2], TITLES[2:]])
    s.check("no-second-session", p.sessions("after"), p.sessions("during"))
    # It may be selected only if the asking terminal was in front. The answer says which it was.
    session, front = s.load("shown.json").get("sessionID"), fronts(before)
    for stem, answer in opens.items():
        now = fronts(s.reply(stem))
        s.check(f"{stem}-front", session in now if answer.get("focused") else now == front, True)
        front = now
    run = p.run("server")
    s.check("server-runs", [run.get("state"), [slot.get("state") for slot in rows(run.get("slots"))]], ["running", ["running"] * 3])
    # The server still lists the ended terminals of the first Open.
    p.opened("known", attached=False)
    s.reply("known-closed")
    made = sorted(set(p.on_server("server")) - set(p.on_server("known")))
    s.check("server-terminals", [len(made), made == p.members("server")], [3, True])
    p.same_run("server", "server-again")
    app = str(ids.get("app"))
    s.check("came-forward", app in s.text("front-after.txt") and app not in s.text("front-before.txt"), False)
    # Five, and one more for each time that a limit refused the first Open.
    seen = [outcome(r) for r in rows(requests_on_server(s, "server-requests").get("requests"))]
    s.check("server-saw", [len(seen) >= 5, [one for one in seen if one != ["answered", "done", None]]], [True, []])
    s.check("no-bell", [b.get("id") for b in rows(s.reply("bells").get("entries"))], [b.get("id") for b in rows(s.reply("bells-before").get("entries"))])
    for stem in ("closed", "close", "terminated"):
        s.reply(stem)


def project_again(s):
    p = ProjectRuns(s, "again")
    p.started_once("first", "remote", "server")
    for stem in ("renamed", "terminated", "closed"):
        s.reply(stem)
    p.opened("again", attached=True)
    p.same_run("server", "server-again", ended=1)
    p.shown("remote-again", "server-again")
    s.check("names", [name for pane in p.names("again") for name in pane], ["Server", "Renamed"])


def project_relaunch(s):
    p = ProjectRuns(s, "relaunch")
    p.started_once("first", "remote", "server")
    p.shown("remote-after", "server")
    s.reply("closed")
    p.opened("again", attached=True)
    p.same_run("server", "server-again")
    p.shown("remote-again", "server-again")
    s.check("names", p.names("again"), [TITLES[:2], TITLES[2:]])


def key_of(info):
    return (info.get("controlledBy") or {}).get("keyHash")


def rows_of(found, ident_):
    return next((row for row in found if row.get("id") == ident_), {})


def project_relaunch_elsewhere(s):
    p = ProjectRuns(s, "relaunchelsewhere")
    s.check("other-started", [other_device(s).get(key) for key in ("started", "adopted")], [True, True])
    p.opened("first", attached=True)
    p.shown("remote", "server")
    s.check("added-exit-code", s.text("added.rc").strip(), "0", needed=True)
    added = s.load("added.json").get("terminals")
    s.check("run-after", [p.run("server-after").get("id"), s.load("added.json").get("run")], [p.run("server").get("id")] * 2)
    s.check("one-more-place", p.members("server-after"), sorted([*p.members("server"), *map(str, added)]))
    s.check("nothing-new-on-server", p.on_server("server", "server-after", "server-again"), p.members("server-after"))
    found = p.shown("remote-after", "server-after")
    s.check("controls-what-it-had", sorted(str(row.get("description")) for row in found if row.get("controlledHere") is True), ["Server", "Tests"])
    session = [one for w in rows(s.reply("after").get("windows")) for one in rows(w.get("sessions"))]
    placed = [[tab.get("id") for tab in rows(pane.get("tabs"))] for pane in panes({"windows": session})]
    new = rows_of(found, added[0]).get("openTabID", MISSING)
    s.check("new-tab-is-last", any(tabs_ and tabs_[-1] == new and len(tabs_) > 1 for tabs_ in placed), True)
    s.check("new-tab-not-selected", new in [pane.get("activeTabID") for pane in panes({"windows": session})], False)
    s.check("never-lost-control", s.text("holder-kept.txt").split("\n")[:-1], ["controls"])
    # The other device took control and let go while the Tab waited for its old stream's end.
    waiting, taken = s.load(worked(s, "waiting")), s.load(worked(s, "taken"))
    s.check("taken-by-another", bool(key_of(waiting)) and bool(key_of(taken)) and key_of(waiting) != key_of(taken), True, needed=True)
    let_go = s.load("let-go.json")
    s.check("let-go-in-time", 0 < let_go.get("seconds", 0) <= 45, True, needed=True)
    s.check("goes-on-watching", [s.load(worked(s, "left")).get("controlledBy"), s.load("left.json").get("observerCount", MISSING)], [None, 1])
    s.check("never-asked-for-control", logged(s, "RemoteTerminalBridge", " opening as controller"), [])
    row = rows_of(p.in_tabs("remote-left"), let_go.get("terminal"))
    s.check("offers-control", [row.get("controlledHere", MISSING), bool(row.get("openTabID"))], [False, True])
    p.counted(1, 2, 3)
    s.check("added-one", [len(s.text("starts-4.txt").split()), s.load("stray-4.json").get("text")], [1, ""])


def project_relaunch_closed(s):
    p = ProjectRuns(s, "relaunchclosed")
    other_device(s)
    p.opened("first", attached=True)
    p.shown("remote", "server")
    s.reply("tab-closed")
    s.check("stays-closed", sorted([str(row.get("description")), row.get("state"), row.get("exitCode")] for row in p.in_tabs("remote-after")),
            [["Server", "running", None], ["Shell", "exited", 7]])
    s.check("still-has-its-place", p.members("server-after"), p.members("server"))
    s.reply("ended-closed")
    p.opened("again", attached=True)
    s.check("names", sorted(name for pane in p.names("again") for name in pane), ["Server", "Tests"])
    p.shown("remote-again", "server-again")
    s.check("same-run", [p.run(stem).get("id") for stem in ("server-after", "server-again")], [p.run("server").get("id")] * 2)
    s.check("nothing-new-on-server", p.on_server("server", "server-after", "server-again"), p.on_server("server"))
    p.counted(1, 2)


def project_relaunch_ended(s):
    p = ProjectRuns(s, "relaunchended")
    p.started_once("first", "remote", "server")
    s.check("ended-exit-code", s.text("over-while-closed.rc").strip(), "0")
    s.check("ended", p.run("ended").get("state", MISSING), "ended")
    s.check("nothing-started", [p.on_server("server-after"), p.run("server-after").get("state")], [p.on_server("server"), "ended"])
    s.check("tabs-stay", [sorted(str(row.get("description")) for row in p.in_tabs("remote-after")), {row.get("state") for row in p.in_tabs("remote-after")} == {"exited"}],
            [sorted(TITLES), True])
    p.opened("again", attached=False)
    s.check("another-run", p.run("server").get("id") != p.run("server-again").get("id"), True)
    s.check("two-starts-in-all", [p.starts("server", "server-again"), len(p.on_server("server", "server-again"))], [2, 6])
    s.check("one-tab-each", sorted(str(row.get("id")) for row in p.in_tabs("remote-again")), p.members("server-again"))
    s.check("names", p.names("again"), [TITLES[:2], TITLES[2:]])
    # The new Session is where the old one was, and that one is gone.
    old, new = s.text("old.txt").strip(), s.load("again.json").get("sessionID", MISSING)
    s.check("had-one-session", p.sessions("after").count(old), 1, needed=True)
    s.check("one-session", p.sessions("again-list"), [new if one == old else one for one in p.sessions("after")])


def project_relaunch_away(s):
    p = ProjectRuns(s, "relaunchaway")
    p.started_once("first", "remote", "server")
    s.check("away", [s.load(f"{stem}.json").get("server") for stem in ("away", "away-again")], ["T", "T"], needed=True)
    tabs_ = sorted(str(row.get("openTabID")) for row in p.in_tabs("remote"))
    for stem in ("away-list", "away-again-list", "after", "back-list"):
        s.check(f"{stem}-tabs-stay", sorted(set(tabs_) & {str(one) for one in tab_ids(s.reply(stem))}), tabs_)
    p.same_run("server", "server-after", "server-again")
    s.check("not-called-over", s.load("said.json").get("over", MISSING), False)
    s.check("controls-again", [row.get("controlledHere") for row in p.shown("remote-after", "server-after")], [True] * 3)
    # The server stood still for longer than a Tab waits, while it still counted the old stream.
    froze = s.load("froze.json")
    s.check("froze-long-enough", froze.get("seconds", 0) > 45, True, needed=True)
    waiting, back = s.load(worked(s, "waiting")), s.load(worked(s, "back"))
    s.check("watched-first", [bool(key_of(waiting)), waiting.get("observerCount", 0) > 0], [True, True], needed=True)
    row = rows_of(p.in_tabs("remote-back"), froze.get("terminal"))
    s.check("control-comes-back", [row.get("controlledHere", MISSING), key_of(back) == key_of(waiting)], [True, True])


def project_ended(s):
    p = ProjectRuns(s, "ended")
    p.started_once("first", "remote", "server")
    for title in TITLES:
        s.reply(f"terminated-{title}")
    s.check("ended", p.run("ended").get("state", MISSING), "ended")
    p.started_once("again", "remote-again", "server-again")
    s.check("another-run", p.run("server").get("id") != p.run("server-again").get("id"), True)
    s.check("two-starts-in-all", [p.starts("server", "server-again"), len(p.on_server("server", "server-again"))], [2, 6])


def project_frozen(s):
    p = ProjectRuns(s, "frozen")
    s.check("frozen-exit-code", s.text("frozen.rc").strip(), "4")
    s.check("frozen-says", "Nothing was opened or started." in s.text("frozen.err"), True)
    s.check("nothing-opened", layout(s.reply("after")), layout(s.reply("before")))
    s.check("nothing-started", [p.on_server("server-frozen"), s.text("server-frozen-run.rc").strip() != "0"], [[], True])
    p.started_once("first", "remote", "server")


def project_dropped(s):
    for what in ("answer", "request"):
        p = ProjectRuns(s, what)
        # A short answer is a refusal, and then nothing that matters got lost.
        word, size = (s.text(f"{what}-lost.txt").split() + ["", "0"])[:2]
        s.check(f"{what}-lost", [word, int(size) >= 4096], [what, True], needed=True)
        p.started_once(what, f"{what}-remote", f"{what}-server", count=12)


def other_device(s):
    s.check("other-exit-code", s.text("other.rc").strip(), "0", needed=True)
    return s.load("other.json")


def project_twice(s):
    p = ProjectRuns(s, "twice")
    other, both = other_device(s), [s.reply(stem) for stem in ("one", "two")]
    s.check("one-session", len({reply.get("sessionID") for reply in both}), 1)
    s.check("made-once", sorted(reply.get("created") is True for reply in both), [False, True])
    made = next((reply for reply in both if reply.get("created")), {})
    s.check("one-of-them-started-it", made.get("attached", False), other.get("started"))
    s.check("same-run", p.run("server").get("id"), other.get("run"))
    s.check("terminals", [len(p.on_server("server")), p.on_server("server") == p.members("server")], [3, True])
    p.shown("remote", "server")


def project_elsewhere(s):
    p = ProjectRuns(s, "elsewhere")
    s.check("other-started", [other_device(s).get(key) for key in ("started", "adopted")], [True, True])
    p.opened("first", attached=True)
    p.opened("again", attached=True)
    p.same_run("server", "server-again")
    for stem, server in (("remote", "server"), ("remote-again", "server-again")):
        found = p.shown(stem, server)
        s.check(f"{stem}-watches-the-other-device", sorted(row.get("controlledHere") is True for row in found), [False, True, True])
    s.check("never-lost-control", s.text("holder-kept.txt").split("\n")[:-1], ["controls"])
    s.check("names", sorted(name for pane in p.names("again") for name in pane), sorted(TITLES))
    p.counted(1, 2, 3)


def project_ended_tab(s):
    p = ProjectRuns(s, "endedtab")
    other_device(s)
    p.opened("first", attached=True)
    p.opened("again", attached=True)
    s.check("ended-tab", sorted([str(row.get("description")), row.get("state"), row.get("exitCode")] for row in p.in_tabs("remote-again")),
            [["Server", "running", None], ["Shell", "running", None], ["Tests", "exited", 7]])
    s.reply("tab-closed")
    p.opened("third", attached=True)
    s.check("names", sorted(name for pane in p.names("third") for name in pane), ["Server", "Shell"])
    p.shown("remote-third", "server-third")
    s.check("same-run", p.run("server-third").get("id"), p.run("server-again").get("id"))
    s.check("nothing-new-on-server", len(p.on_server("server-again", "server-third")), 3)
    p.counted(1, 3)


def project_detach(s):
    p = ProjectRuns(s, "detach")
    other_device(s)
    p.opened("first", attached=True)
    p.shown("remote", "server")
    s.reply("detached")
    s.check("control-is-free", p.run("detached").get("connected", MISSING), [])
    s.check("not-in-a-tab", [len(labelled(rows(s.reply("remote-detached").get("terminals")), p.id)), p.in_tabs("remote-detached")], [3, []])
    p.opened("again", attached=True)
    p.same_run("server", "server-detached", "server-again")
    before, after = ([[slot.get("slot"), slot.get("terminal")] for slot in rows(p.run(stem).get("slots"))] for stem in ("server", "server-again"))
    s.check("same-places", after, before)
    s.check("names", p.names("again"), p.names("first"))
    s.check("controls-again", [row.get("controlledHere") for row in p.shown("remote-again", "server-again")], [True] * 3)
    p.counted(1, 2, 3)


# What the server keeps of the Panes (#1134), and what a Session shows, both as nested lists: a
# Terminal Pane is the names of its Tabs, a view its kind, a Split {direction: [...]}.

def split_of(direction, children):
    """A Split inside one of the same direction is part of it, as in the arrangement."""
    return {direction: [one for child in children for one in (child[direction] if isinstance(child, dict) and direction in child else [child])]}


def arranged_node(node, name):
    if not isinstance(node, dict):
        return None
    if isinstance(node.get("pane"), list):
        return [name(slot) for slot in node["pane"]]
    if isinstance(node.get("view"), dict):
        return node["view"].get("kind")
    return split_of(str(node.get("split")), [arranged_node(one, name) for one in rows(node.get("children"))])


def shown_node(node, name):
    if not isinstance(node, dict):
        return None
    if isinstance(node.get("leaf"), dict):
        pane = node["leaf"].get("pane") or {}
        return [name(tab) for tab in rows(pane.get("tabs"))] if pane.get("kind") == "terminal" else pane.get("kind")
    split = node.get("split") or {}
    return split_of(str(split.get("direction")), [shown_node(split.get(side), name) for side in ("left", "right")])


class Arranged(ProjectRuns):
    def arrangement(self, stem):
        try:
            data = json.loads(self.run(stem).get("arrangement") or "{}")
        except (TypeError, ValueError, RecursionError):
            data = {}
        return data if isinstance(data, dict) else {}

    def has(self, stem, wanted, writes):
        """The server's arrangement, and how often Batty wrote it since the start: once for each change."""
        data, revision = self.arrangement(stem), self.run(stem).get("arrangementRevision", MISSING)
        titles = data.get("titles") or {}
        self.s.check(f"{stem}-arranged", arranged_node(data.get("root"), lambda slot: titles.get(slot, slot)), wanted)
        self.s.check(f"{stem}-writes", revision - 1 if isinstance(revision, int) else revision, writes)
        # The other device's Tab comes from no saved one.
        self.s.check(f"{stem}-origins", sorted(map(str, (data.get("saved") or {}).values())), ["0.0", "0.1", "1.0"])

    def session(self, opened_, tree):
        return next(iter(inside_session(self.s.reply(tree), self.s.load(f"{opened_}.json").get("sessionID", MISSING))), {}).get("root")

    def looks(self, opened_, tree, wanted):
        self.s.check(f"{tree}-shows", shown_node(self.session(opened_, tree), lambda tab: tab.get("title")), wanted)

    def terminals_in(self, opened_, tree, remote):
        """The same with the terminals in place of the names."""
        by_tab = {row.get("openTabID"): row.get("id") for row in self.in_tabs(remote)}
        return shown_node(self.session(opened_, tree), lambda tab: by_tab.get(tab.get("id")))


def project_arranged(s):
    p = Arranged(s, "arranged")
    p.started_once("first", "remote", "server")
    p.has("server", {"horizontal": [TITLES[:2], TITLES[2:]]}, writes=0)
    for stem in ("renamed", "view-git-status", "view-system-metrics"):
        s.reply(stem)
    one = {"horizontal": [{"vertical": [TITLES[:2], "git-status"]}, ["Renamed"]]}
    two = {"horizontal": [{"vertical": [TITLES[:2], "git-status"]}, {"vertical": [["Renamed"], "system-metrics"]}]}
    p.has("with-git-status", one, writes=1)
    p.has("with-system-metrics", two, writes=2)
    p.looks("first", "before", two)
    p.opened("again", attached=True)
    p.looks("again", "again-list", two)
    s.check("same-terminals", p.terminals_in("again", "again-list", "remote-again"), p.terminals_in("first", "before", "remote"))
    p.shown("remote-again", "server-again")
    p.has("server-again", two, writes=2)
    # Only the view was closed for good.
    s.reply("tab-closed")
    s.reply("view-closed")
    three = {"horizontal": [TITLES[:2], {"vertical": [["Renamed"], "system-metrics"]}]}
    p.has("without-git-status", three, writes=3)
    p.opened("third", attached=True)
    p.looks("third", "third-list", three)
    p.shown("remote-third", "server-third")
    p.has("server-third", three, writes=3)
    p.same_run("server", "server-again", "server-third")


def project_arranged_both(s):
    p = Arranged(s, "arrangedboth")
    p.started_once("first", "remote", "server")
    for stem in ("view-git-status", "view-system-metrics"):
        s.reply(stem)
    p.has("with-git-status", {"horizontal": [{"vertical": [TITLES[:2], "git-status"]}, TITLES[2:]]}, writes=1)
    s.check("added-exit-code", s.text("added.rc").strip(), "0", needed=True)
    added = s.load("added.json")
    s.check("one-more-place", p.members("added"), sorted([*p.members("server"), *map(str, added.get("terminals") or [])]))
    p.opened("again", attached=True)
    both = {"horizontal": [{"vertical": [[*TITLES[:2], "Elsewhere"], "git-status"]}, {"vertical": [TITLES[2:], "system-metrics"]}]}
    p.has("with-system-metrics", both, writes=2)
    p.looks("again", "before", both)
    p.opened("third", attached=True)
    p.looks("third", "third-list", both)
    s.check("same-terminals", p.terminals_in("third", "third-list", "remote-third"), p.terminals_in("again", "before", "remote-again"))
    p.shown("remote-third", "server-third")
    p.has("server-third", both, writes=2)
    s.check("same-run", [p.run("server-third").get("id"), added.get("run")], [p.run("server").get("id")] * 2)
    s.check("nothing-new-on-server", p.on_server("server", "server-third"), p.members("added"))
    s.check("added-one", [len(s.text("starts-4.txt").split()), s.load("stray-4.json").get("text")], [1, ""])


def with_ids(p, remote, wanted):
    """`wanted` with the Project's terminals of `remote`, by their names, in place of the names. A server
    goes on listing those that ended, so another Project's can have the same names."""
    s = p.s
    ids = {row.get("description"): row.get("id") for row in p.in_tabs(remote)}

    def swap(node):
        if isinstance(node, str):
            return node
        if isinstance(node, dict):
            return {direction: [swap(one) for one in children] for direction, children in node.items()}
        if lost := [name for name in node if not ids.get(name)]:
            raise Unreadable(f"{s.name}/{remote}.json names no terminal {lost[0]}")
        return [ids[name] for name in node]
    return swap(wanted)


def focus_of(s, stem, without=MISSING):
    """Every Window, Session, Pane and Tab in order, and which of them are in front. All but the Tab
    `without`. What the list doesn't say can't be compared."""
    found = []
    for window in rows(s.reply(stem).get("windows")):
        found.append(["window", window.get("id"), window.get("selectedSessionID")])
        for one in rows(window.get("sessions")):
            found.append(["session", one.get("id")])
            for pane in panes({"windows": one.get("root")}):
                ids = [tab.get("id") for tab in rows(pane.get("tabs"))]
                if type(pane.get("isFocused")) is not bool or not all([pane.get("activeTabID"), *ids]):
                    raise Unreadable(f"{s.name}/{stem}.json doesn't say which Pane or Tab is in front")
                found.append(["pane", pane.get("id"), pane["isFocused"], pane["activeTabID"], [i for i in ids if i != without]])
    if any(not part for entry in found for part in entry[1:2]) or not all(entry[2] for entry in found if entry[0] == "window"):
        raise Unreadable(f"{s.name}/{stem}.json lacks an id or the Session in front")
    return found


def unreachable(s, stem):
    s.check(f"{stem}-kinds", [(one.get("error") or {}).get("kind") for one in rows(s.reply(stem).get("errors"))], ["unreachable"], needed=True)


def project_arranged_away(s):
    p = Arranged(s, "arrangedaway")
    p.started_once("first", "remote", "server")
    start = {"horizontal": [TITLES[:2], TITLES[2:]]}
    p.has("server", start, writes=0)
    unreachable(s, "away")
    s.reply("view-system-metrics")
    changed = {"horizontal": [TITLES[:2], {"vertical": [TITLES[2:], "system-metrics"]}]}
    p.looks("first", "before", changed)
    # It had no way to the server, before the quit or after it.
    p.has("with-system-metrics", start, writes=0)
    unreachable(s, "away-again")
    p.has("server-away", start, writes=0)
    # Terminals by the ids of their Tabs, which stay the same over a relaunch.
    ids = with_ids(p, "remote", changed)
    p.looks("relaunched", "relaunched-list", changed)
    s.check("tabs-stay", p.terminals_in("relaunched", "relaunched-list", "remote"), ids)
    p.has("server-after", changed, writes=1)
    p.looks("relaunched", "after", changed)
    s.check("tabs-stay-after", p.terminals_in("relaunched", "after", "remote-after"), ids)
    s.check("controls-again", [row.get("controlledHere") for row in p.shown("remote-after", "server-after")], [True] * 3)
    # What the server has is what an attach shows, here or on another Mac.
    p.opened("again", attached=True)
    p.looks("again", "again-list", changed)
    s.check("same-terminals", p.terminals_in("again", "again-list", "remote-again"), ids)
    p.shown("remote-again", "server-again")
    p.has("server-again", changed, writes=1)
    stems = ("server", "server-away", "server-after", "server-again")
    p.same_run(*stems)
    s.check("one-start", p.starts(*stems), 1)


def project_added(s):
    p = Arranged(s, "added")
    p.started_once("first", "remote", "server")
    start = {"horizontal": [TITLES[:2], TITLES[2:]]}
    p.has("server", start, writes=0)
    s.check("focus-exit-code", s.text("focus.rc").strip(), "0")
    before = focus_of(s, "before")
    session = p.session("first", "before")
    s.check("focus-elsewhere", [[tab.get("title") for tab in rows(pane.get("tabs"))] for pane in panes({"windows": session}) if pane["isFocused"]], [TITLES[2:]], needed=True)
    s.check("added-exit-code", s.text("added.rc").strip(), "0", needed=True)
    added = s.load("added.json")
    new = [str(one) for one in added.get("terminals") or []]
    s.check("added-to-the-run", [added.get("run"), len(new)], [p.run("server").get("id"), 1], needed=True)
    s.check("one-more-place", p.members("added"), sorted([*p.members("server"), *new]))
    # Nobody has given it a place, so it is last in the first terminal Pane, now and after an attach.
    shown_ = {"horizontal": [[*TITLES[:2], "Elsewhere"], TITLES[2:]]}
    p.looks("first", "after", shown_)
    found = p.shown("remote-added", "server-added")
    ids = with_ids(p, "remote-added", shown_)
    s.check("shows-the-added-one", p.terminals_in("first", "after", "remote-added"), ids)
    s.check("only-watches", sorted([str(row.get("description")), row.get("controlledHere")] for row in found), sorted([["Elsewhere", False], *([name, True] for name in TITLES)]))
    s.check("all-else-as-before", focus_of(s, "after", without=rows_of(found, new[0]).get("openTabID", MISSING)), before)
    p.has("server-added", start, writes=0)
    p.opened("again", attached=True)
    p.looks("again", "again-list", shown_)
    s.check("same-terminals", p.terminals_in("again", "again-list", "remote-again"), ids)
    p.shown("remote-again", "server-again")
    p.has("server-again", start, writes=0)
    s.check("same-run", [p.run(stem).get("id") for stem in ("server-added", "server-again")], [p.run("server").get("id")] * 2)
    s.check("nothing-new-on-server", p.on_server("server", "server-added", "server-again"), p.members("added"))
    s.check("all-run", [slot.get("state") for slot in rows(p.run("server-again").get("slots"))], ["running"] * 4)
    s.check("added-one", [len(s.text("starts-4.txt").split()), s.load("stray-4.json").get("text")], [1, ""])


def project_reconnect_held(s):
    p = ProjectRuns(s, "held")
    p.started_once("first", "remote", "server")
    s.reply("closed")
    s.check("same-key", bool(key_of(s.load(worked(s, "held")))), True, needed=True)
    listed = rows(s.reply("remote-reconnected").get("terminals"))
    # The holder has this Mac's key, so `controlledHere` is true for its terminal too. The role is the Tab's own.
    for name, role in (("held", "observer"), ("free", "controller")):
        attached = s.reply(f"attach-{name}")
        row = rows_of(listed, attached.get("terminalID"))
        s.check(f"{name}-tab", [row.get("openTabID"), attached.get("role"), row.get("controlledHere")], [attached.get("tabID"), role, True])
    s.check("held-tab-never-controls", logged(s, "RemoteTerminalBridge", " live as controller"), [])
    s.check("never-lost-control", s.text("holder-kept.txt").split("\n")[:-1], ["controls"])
    # With `ifUncontrolled` the server refuses, so only a request without it takes anything.
    s.check("never-took-control", [line for line in logged(s, "RemoteTerminalBridge", " opening as controller") if "(ifUncontrolled)" not in line], [])
    p.same_run("server", "server-after")


def lines_of(s, file):
    return len([line for line in s.text(file).split("\n") if line.strip()])


def alive(p, stem):
    return sorted(str(row.get("id")) for row in labelled(server_rows(p.s, f"{stem}-all"), p.id) if "running" in (row.get("state") or {}))


def ids_of(found):
    return sorted(str(row.get("id")) for row in rows(found))


def project_end(s):
    p = ProjectRuns(s, "end")
    s.check("other-started", [other_device(s).get(key) for key in ("started", "adopted")], [True, False])
    p.opened("first", attached=True)
    p.shown("remote", "server")
    # Without --force: a list, and nothing else.
    s.check("refused-exit-code", s.text("refused.rc").strip(), "4")
    refused = s.load("refused.json")
    s.check("refused-says", [refused.get("state", MISSING), refused.get("ended"), refused.get("projectID", "").lower() == str(p.id).lower()], ["running", [], True])
    s.check("refused-names-them", ids_of(refused.get("remaining")), p.members("server"))
    s.check("refused-says-why", any(str(row.get("reason")).startswith("Controlled from ") for row in rows(refused.get("remaining"))), True)
    s.check("refused-ends-nothing", [p.run("server-refused").get("id"), alive(p, "server-refused")], [p.run("server").get("id"), p.members("server")])
    s.check("never-lost-control", s.text("holder-refused.txt").split("\n")[:-1], ["controls"])
    ended = s.reply("ended")
    s.check("ended-says", [ended.get("state"), ids_of(ended.get("ended")), ended.get("remaining")], ["ended", p.members("server"), []])
    s.check("sent-once", lines_of(s, "sent.txt"), 1)
    s.check("nothing-runs", [alive(p, "server-ended"), p.run("server-ended").get("state")], [[], "ended"])
    s.check("not-in-a-tab", p.in_tabs("remote-ended"), [])
    s.check("session-gone", s.load("first.json").get("sessionID") in [one.get("id") for w in rows(s.reply("ended-list").get("windows")) for one in rows(w.get("sessions"))], False)
    s.check("other-stream-ended", [line.split(":")[0] for line in s.text("holder.txt").split("\n")[:-1]], ["controls", "ended"])
    # The next one is new, and has none of the old terminals.
    p.opened("again", attached=False)
    s.check("another-run", p.run("server").get("id") != p.run("server-again").get("id"), True)
    s.check("no-old-terminal", sorted(set(p.members("server")) & set(p.members("server-again"))), [])
    s.check("again-terminals", [len(p.members("server-again")), alive(p, "server-again") == p.members("server-again")], [3, True])
    s.check("one-start", p.starts("server-again"), 1)
    p.shown("remote-again", "server-again")
    s.check("one-session", p.sessions("again-list"), [*p.sessions("ended-list"), s.load("again.json").get("sessionID", MISSING)])


def end_fits(p, stem, server):
    """What `remote terminate --project` said, beside what runs."""
    s, said, running = p.s, p.s.load(f"{stem}.json"), alive(p, server)
    error, state, code = said.get("error"), said.get("state", MISSING), s.text(f"{stem}.rc").strip()
    if isinstance(error, dict):
        s.check(f"{stem}-fits", [code, "Nothing was ended." in str(error.get("message")), running], ["4", True, p.members("server")])
    elif state == "unknown":
        s.check(f"{stem}-fits", [code, state], ["5", "unknown"])
    elif state == "running":
        # One that was told to end may be gone by the time the server is asked.
        left = rows(said.get("remaining"))
        going = {str(row.get("id")) for row in left if str(row.get("reason")).startswith("told to end")}
        s.check(f"{stem}-fits", [code, state, sorted(set(running) | going)], ["4", "running", ids_of(left)])
    else:
        s.check(f"{stem}-fits", [code, state, running], ["0", "ended", []])


def project_end_frozen(s):
    p = ProjectRuns(s, "endfrozen")
    p.started_once("first", "remote", "server")
    # The server stood still before it was asked, so no End went out.
    s.check("frozen-exit-code", s.text("frozen.rc").strip(), "4")
    s.check("frozen-sent", lines_of(s, "frozen-sent.txt"), 0)
    end_fits(p, "frozen", "server-frozen")
    s.check("frozen-ends-nothing", alive(p, "server-frozen"), p.members("server"))
    s.check("midway-sent", lines_of(s, "midway-sent.txt"), 1, needed=True)
    end_fits(p, "midway", "server-midway")
    s.check("nothing-started", p.on_server("server", "server-frozen", "server-midway"), p.members("server"))


def project_commands(s):
    p = ProjectRuns(s, "commands")
    s.check("other-started", [other_device(s).get(key) for key in ("started", "adopted")], [True, False])
    p.opened("first", attached=True)
    p.opened("again", attached=True)
    s.check("each-command-ran-once", [s.text(f"starts-{n}.txt").split() for n in (1, 2, 3)], [["ran"]] * 3)
    s.check("nothing-typed-again", s.load("typed.json").get("typedAgain", MISSING), False)
    s.check("terminals", [len(p.on_server("server-again")), p.on_server("server-again") == p.members("server-again")], [3, True])
    p.shown("remote-again", "server-again")


# --- A server that is started again on its home (#1310) ------------------------------
#
# It keeps its key, address, pairings and data and loses its terminals. Its list starts
# empty then, so whatever is in it afterwards was started since.

RESTART = "testServer.restart"
TAB_SAYS = re.compile(r"\b(dropped; reconnect|opening as|live as|unreachable; |reconnecting now|connecting anew|created|stopped: \S+|isn't listening: \S+)")

MADE = re.compile(r":RemoteTerminalBridge\] .* terminal (\S+) create(?:d| answered when repeated)\b")


def restarted(s, n):
    """The same server for everyone who knows it, but another process, started for the nth time."""
    before, after = s.load("ready-0.json"), s.load(f"ready-{n}.json")
    s.check(f"restart-{n}", [after.get("restarts"), after.get("lastStart"), after.get("pid") not in [s.load(f"ready-{one}.json").get("pid") for one in range(n)]], [n, "restart", True], needed=True)
    same = ("address", "pin", "home", "instance", "socket")
    s.check(f"same-server-{n}", [after.get(key, MISSING) == before.get(key) for key in same], [True] * len(same))


def session_ids(tree):
    """Window by window, also those without a Tab."""
    return [[one.get("id") for one in rows(w.get("sessions"))] for w in rows(tree.get("windows"))]


def server_restart(s):
    ready = s.load("ready-0.json")
    s.check("first-start", [ready.get("restarts"), ready.get("lastStart"), ready.get("keepsHome")], [0, "start", False])
    for n in (1, 2):
        restarted(s, n)
        ids = s.load(f"ids-{n}.json")
        both = [ids.get("behind"), ids.get("front")]
        before, after = s.reply(f"before-{n}"), s.reply(f"after-{n}")
        active = [pane.get("activeTabID") for pane in panes(before)]
        s.check(f"one-behind-{n}", [tab in active for _, tab in both], [False, True], needed=True)
        s.check(f"ran-before-{n}", on_server(s, f"server-before-{n}"), sorted(terminal for terminal, _ in both), needed=True)
        s.check(f"nothing-started-{n}", on_server(s, f"server-after-{n}"), [])
        # Nor anything that has ended already: Batty Beta logs each terminal that it makes.
        made = [found[1] for line in s.text(f"made-{n}.txt").split("\n") if (found := MADE.search(line))]
        s.check(f"nothing-made-{n}", [one for one in made if one not in [terminal for terminal, _ in both]], [])
        s.check(f"tabs-{n}", tabs(after), tabs(before))
        s.check(f"sessions-{n}", session_ids(after), session_ids(before))
        for name in ("behind", "front"):
            said = [found[1] for line in s.text(f"events-{name}-{n}.txt").split("\n") if ":RemoteTerminalBridge] " in line and (found := TAB_SAYS.search(line))]
            s.check(f"{name}-says-gone-{n}", said[-1:] in (["stopped: gone"], ["isn't listening: over"]), True)
            s.check(f"{name}-ran-once-{n}", lines_of(s, f"starts-{name}-{n}.txt"), 1)
        # Batty Beta reaches it, with the key that it paired with.
        remote = s.reply(f"remote-{n}")
        s.check(f"reached-{n}", [rows(remote.get("errors")), rows(remote.get("terminals"))], [[], []])
        for name in ("behind", "front"):
            s.reply(f"closed-{name}-{n}")
    s.check("home-left", s.load("left.json").get("home", MISSING), False)


def project_server_restart(s):
    restarted(s, 1)
    kept, back = ProjectRuns(s, "kept"), ProjectRuns(s, "back")
    s.check("other-started", [other_device(s).get(key) for key in ("started", "adopted")], [True, False])
    kept.opened("kept", attached=True)
    kept.shown("kept-remote", "kept-server")
    back.started_once("back", "back-remote", "back-server")
    said = s.text("over.txt").split("\n")
    for p, name in ((kept, "kept"), (back, "back")):
        s.check(f"{name}-lost", [p.run(f"{name}-server-after").get("state"), {slot.get("state") for slot in rows(p.run(f"{name}-server-after").get("slots"))} == {"lost"}], ["lost", True])
        mine = [line for line in said if f"project {str(p.id).lower()} of session" in line and "isn't running any more" in line]
        s.check(f"{name}-said-lost", bool(mine) and all("started again false, lost true" in line for line in mine), True)
        s.check(f"{name}-nothing-started", p.on_server(f"{name}-server-after"), [])
    before, after, again = (s.reply(stem) for stem in ("before", "after", "back-again-list"))
    s.check("tabs-stay", tabs(after), tabs(before))
    s.check("sessions-stay", session_ids(after), session_ids(before))
    # The one that is opened comes back in its Session, once, and the other one stays over.
    first, reply, third = s.reply("back"), s.reply("back-again"), s.reply("back-third")
    for stem, answer in (("back-again", reply), ("back-third", third)):
        s.check(f"{stem}-opened", [answer.get("created"), answer.get("attached", False), answer.get("note"), answer.get("sessionID")], [False, False, None, first.get("sessionID", MISSING)])
    s.check("one-session", back.sessions("back-again-list"), back.sessions("before"))
    s.check("names", back.names("back-again"), [TITLES[:2], TITLES[2:]])
    s.check("comes-back", [back.run("back-server-again").get("state"), len(back.members("back-server-again")), alive(back, "back-server-again") == back.members("back-server-again")], ["running", 3, True])
    s.check("other-terminals", sorted(set(back.members("back-server-again")) & set(back.members("back-server"))), [])
    s.check("started-once", [back.starts("back-server-again", "back-server-third"), back.on_server("back-server-again", "back-server-third") == back.members("back-server-again")], [1, True])
    s.check("same-run", back.run("back-server-third").get("id"), back.run("back-server-again").get("id"))
    back.shown("back-remote-again", "back-server-again")
    s.check("kept-stays-over", [kept.run("kept-server-third").get("state"), kept.on_server("kept-server-third")], ["lost", []])
    here = kept.s.load("kept.json").get("sessionID")
    s.check("kept-tabs-stay", tabs({"windows": inside_session(again, here)}), tabs({"windows": inside_session(before, here)}))
    s.check("each-command-ran-once", [s.text(f"starts-{n}.txt").split() for n in (1, 2, 3)], [["ran"]] * 3)
    s.check("nothing-typed-again", s.load("typed.json").get("typedAgain", MISSING), False)
    for stem in ("kept-closed", "back-closed"):
        s.reply(stem)
    s.check("home-left", s.load("left.json").get("home", MISSING), False)


def inside_session(tree, session):
    return [one for w in rows(tree.get("windows")) for one in rows(w.get("sessions")) if one.get("id") == session]


NEEDS = {"server-restart": RESTART, "project-server-restart": RESTART}


def left_out(root, name, pid):
    """Why the scenario didn't run on this Belfry, or nothing when it did."""
    s = Scenario(root, name, {})
    if not (root / name / "not-run.txt").is_file():
        return None
    why, meta = s.text("not-run.txt").strip(), s.load("meta.json")
    listed = s.load("ready-before.json").get("capabilities") or []
    if name not in NEEDS or NEEDS[name] in listed or not why:
        raise Unreadable(f"{name} didn't run, though the server lists what it needs: {quoted(listed)}")
    if [meta.get("done"), meta.get("pidBefore"), meta.get("pidAfter")] != [True, pid, pid]:
        raise Unreadable(f"{name} didn't run, and Batty Beta isn't the one from before")
    return why


class Prompts:
    """Batty Beta's Bell Feed while macOS shows real permission prompts (#1354)."""

    def __init__(self, s):
        self.s = s
        self.phases = {one["phase"]: one for one in self.lines("phases.jsonl", ("phase", "at", "rings"))}
        self.seen = self.lines("bells.jsonl", ("at",))

    def lines(self, file, needed=()):
        try:
            found = [json.loads(line) for line in self.s.text(file).splitlines() if line.strip()]
            for one in found:
                [one[key] for key in needed]
        except (ValueError, KeyError, TypeError):
            raise Unreadable(f"{self.s.name}/{file} can't be read") from None
        return found

    def phase(self, name):
        if name not in self.phases:
            raise Unreadable(f"{self.s.name} didn't get to {name}")
        return self.phases[name]

    def rows(self, name):
        """The prompts in the Feed at that moment."""
        self.phase(name)
        return [row for row in rows(self.s.reply(f"bells-{name}").get("entries")) if str(row.get("title") or "").startswith("macOS ")]

    def rings(self, name, since=None):
        return self.phase(name)["rings"] - (self.phase(since)["rings"] if since else 0)

    def between(self, first, last):
        """Every state of the Feed's prompts from one phase to another, with the one before."""
        start, end = self.phase(first)["at"], self.phase(last)["at"]
        states = [one for one in self.seen if "entries" in one and one["at"] <= end]
        before = [one for one in states if one["at"] <= start][-1:]
        return [rows(one["entries"]) for one in before + [one for one in states if one["at"] > start]]

    def told(self):
        """Each prompt's versions, as the server told them, and without what Batty doesn't read yet."""
        found = {}
        for file in sorted(path.name for path in (self.s.root / self.s.name).glob("snapshots-*.jsonl")):
            for line in self.lines(file, ("data",)):
                for prompt in rows(line["data"].get("prompts")):
                    version = {key: value for key, value in prompt.items() if key not in ("confidence", "firstSeenAt")}
                    versions = found.setdefault(prompt.get("id"), [])
                    if version not in versions[-1:]:
                        versions.append(version)
        return found

    def shown(self, *texts, phase="shown", tab=None):
        """One entry for each of `texts`, whose words it has, and one notification for each prompt."""
        found = self.rows(phase)
        self.s.check("nothing-before", self.rows("ready"), [], needed=True)
        self.s.check(f"{phase}-entries", len(found), len(texts), needed=True)
        for words in texts:
            fits = [row for row in found if all(word in row["title"] for word in words)]
            self.s.check(f"says-{words[0].split()[-1]}", len(fits) or [row["title"] for row in found], 1)
        self.s.check(f"{phase}-unread", [row.get("seen") for row in found], [False] * len(found))
        self.s.check("on-its-tab" if tab else "on-no-tab", [row.get("tabID") for row in found], [tab] * len(found))
        self.s.check(f"{phase}-notifications", self.rings(phase), len(texts))
        self.s.check("never-more", max(len(state) for state in self.between("ready", phase)) <= len(texts), True)
        self.s.notes += [f"{phase}: {row['title']}" for row in found]
        return found

    def same(self, name, found, since="shown"):
        """The same entries, and nothing rang since."""
        self.s.check(f"{name}-same", sorted(row["id"] for row in self.rows(name)), sorted(row["id"] for row in found))
        self.s.check(f"{name}-no-new-ring", self.rings(name, since), 0)

    def gone(self, since="shown"):
        self.s.check("gone", [row["title"] for row in self.rows("gone")], [])
        self.s.check("gone-no-new-ring", self.rings("gone", since), 0)

    def late_details(self):
        """What came later changed the entry that was there."""
        later = [versions for versions in self.told().values() if len(versions) > 1]
        states = [state for state in self.between("ready", "shown") if state]
        self.s.check("one-id", len({row["id"] for state in states for row in state}), 1)
        if not later:
            self.s.notes.append("the details came with the first snapshot, so no change of the entry was seen")
            return
        texts = [state[0]["title"] for state in states]
        if len(set(texts)) == 1:
            # A poll every 0.3 s can miss the first text, so that alone proves no fault.
            self.s.notes.append(f"the server changed the prompt {len(later[0]) - 1} times; only the last text was seen in the Feed")
        else:
            self.s.notes.append(f"first text: {texts[0]}")


def prompts_app(s):
    p = Prompts(s)
    p.shown(["access to the camera", "\u201cPromptLab\u201d"])
    p.late_details()
    p.gone()


def prompts_terminal(s):
    p = Prompts(s)
    p.shown(["access to the Desktop folder", "\u201cls\u201d"], tab=s.reply("open").get("tabID", MISSING))
    p.late_details()
    p.gone()


def prompts_two(s):
    p = Prompts(s)
    p.shown(["access to the keychain", "a program named \u201c"], ["access to the local network", "an app that calls itself \u201cPromptLab\u201d"])
    p.gone()


def prompts_restart(s):
    p = Prompts(s)
    restarts = s.load("ready-1.json")
    s.check("server-restarted", [restarts.get("restarts"), restarts.get("lastStart")], [1, "restart"], needed=True)
    s.check("server-still-tells", s.load("prompts-after.json").get("enabled", MISSING), True)
    s.check("same-prompt", len(p.told()), 1, needed=True)
    found = p.shown(["access to contacts", "\u201cPromptLab\u201d"])
    # Its terminals are gone with it, and then Batty may have no reason to follow the server.
    away = [state for state in p.between("shown", "tab-open") if not state]
    s.notes.append(f"after the server's restart the entry was {'gone for a while' if away else 'there all the time'}; before a new Tab was open: {len(p.rows('server-back'))} entries")
    s.check("server-back-no-new-ring", p.rings("server-back", "shown"), 0)
    p.same("tab-open", found)
    p.same("watch-back", found)
    s.check("watch-never-gone", [len(state) for state in p.between("tab-open", "watch-back") if len(state) != 1], [])
    p.gone()


def prompts_off(s):
    p = Prompts(s)
    s.check("nothing-before", p.rows("ready"), [], needed=True)
    s.check("real-prompt", len(p.told()), 1, needed=True)
    s.check("off-entries", [row["title"] for row in p.rows("off")], [])
    s.check("off-never", [state for state in p.between("ready", "off") if state], [])
    s.check("off-notifications", p.rings("off"), 0)
    s.check("on-again-entries", len(p.rows("on-again")), 1)
    s.check("on-again-notifications", p.rings("on-again"), 1)
    p.gone("on-again")


def prompts_lock(s):
    """What happens is noted: nobody has said what should (macOS 26 reports no lock)."""
    p = Prompts(s)
    found = p.shown(["access to calendars", "\u201cPromptLab\u201d"])
    for name in ("locked", "unlocked"):
        here = p.rows(name)
        same = [row["id"] for row in here] == [row["id"] for row in found]
        s.notes.append(f"{name}: {len(here)} entries{', the same' if same else ''}, {p.rings(name, 'shown')} new notifications")
    said = [[line["data"].get(key) for key in ("watcher", "complete", "reason")] for line in p.lines("snapshots-1.jsonl", ("data",))]
    s.notes.append("the server said (watcher, complete, reason): " + json.dumps([one for n, one in enumerate(said) if one not in said[:n]]))
    s.notes.append(f"after the answer: {len(p.rows('gone'))} entries, {p.rings('gone', 'shown')} new notifications")


def prompts_switch(s):
    p = Prompts(s)
    found = p.shown(["access to the keychain", "a program named \u201c"])
    p.same("away", found)
    s.check("away-never-gone", [len(state) for state in p.between("shown", "away") if len(state) != 1], [])
    back = s.load("back.json")
    if back.get("back") is not True:
        raise Unreadable("the guest's session could not be brought back to the front, so the way back wasn't tested")
    if back.get("open") is True:
        p.same("back", found)
        s.check("back-never-gone", [len(state) for state in p.between("away", "back") if len(state) != 1], [])
    else:
        s.notes.append("macOS had ended the prompt by the time the session was back")
        s.check("back-entries", len(p.rows("back")), 0)
    p.gone()


# Only when named, and not among those that a run of everything leaves out.
PROMPTS = {"prompts-app": prompts_app, "prompts-terminal": prompts_terminal, "prompts-two": prompts_two, "prompts-restart": prompts_restart,
           "prompts-off": prompts_off, "prompts-lock": prompts_lock, "prompts-switch": prompts_switch}
STAND_IN = {"servers": servers, "list": list_, "refused": refused, "attach": attach, "observe": observe, "detach": detach, "off": off}
REAL = {"create": create, "drop": drop, "half-open": half_open, "half-open-path": half_open_path, "relaunch": relaunch, "relaunch-quick": relaunch_quick, "requests": requests, "changes": changes,
        "no-client": no_client, "close-keeps": close_keeps, "child-request": child_request,
        "show": show, "terminal-show-front": terminal_show_front, "split": split, "split-wait": split_wait, "tab-new": tab_new, "view": view, "focus": focus, "dev-servers": dev_servers, "session-new": session_new, "closes": closes, "bells": bells,
        "unshown": unshown, "unshown-elsewhere": unshown_elsewhere, "unshown-ended": unshown_ended, "unshown-many": unshown_many, "child": child, "modes-late": modes_late, "control-named": control_named,
        "needs-you": needs_you, "needs-you-alone": needs_you_alone, "ended": ended,
        "server-back": server_back, "project-save": project_save, "project-open": project_open, "project-start": project_start, "project-again": project_again, "project-relaunch": project_relaunch,
        "project-relaunch-elsewhere": project_relaunch_elsewhere, "project-relaunch-closed": project_relaunch_closed,
        "project-relaunch-ended": project_relaunch_ended, "project-relaunch-away": project_relaunch_away, "project-ended": project_ended,
        "project-frozen": project_frozen, "project-dropped": project_dropped, "project-twice": project_twice, "project-elsewhere": project_elsewhere,
        "project-ended-tab": project_ended_tab, "project-detach": project_detach, "project-arranged": project_arranged, "project-arranged-both": project_arranged_both,
        "project-arranged-away": project_arranged_away, "project-added": project_added,
        "project-reconnect-held": project_reconnect_held, "project-end": project_end, "project-end-frozen": project_end_frozen, "project-commands": project_commands,
        "server-restart": server_restart, "project-server-restart": project_server_restart, "server-gone": server_gone, "view-only": view_only}
SCENARIOS = {**STAND_IN, **REAL}
SLOW = {"unshown-many", "needs-you-alone", "server-back"}
BY_NAME = {"server-restart"}
TYPES = {"project-commands", "project-server-restart"}  # into a login shell, whose history keeps it
SAVES = {name for name in REAL if name.startswith("project-")} - TYPES
RESTARTS = {"prompts-off", "off", "control-named", "project-relaunch", "project-relaunch-elsewhere", "project-relaunch-closed", "project-relaunch-ended", "project-relaunch-away", "project-twice", "project-elsewhere", "project-ended-tab", "project-detach", "project-arranged-both", "project-arranged-away", "project-added", "project-end", "project-commands", "server-restart", "project-server-restart", "relaunch", "relaunch-quick", "unshown", "unshown-elsewhere", "unshown-ended", "unshown-many", "view-only"}


# `only_reads` in remote-loop-scenarios.zsh: calls that may be asked again though nothing says whether they were done.
READS = re.compile(r"[\w-]+: batty (list|session info|pane output)( .*)?")


def display_waits(s):
    """What the runner asked again, because macOS held the app up until its frame was shown."""
    if not (s.root / s.name / "display-waits.txt").exists():
        return
    if s.level != "vm":
        raise Unreadable(f"{s.name}/display-waits.txt: only the VM has no display")
    lines, seen = s.text("display-waits.txt").splitlines(), {}
    if len(lines) > 3:
        raise Unreadable(f"{s.name}/display-waits.txt: {len(lines)} calls were asked again, and three is the most")
    for line in lines:
        call = line.partition(":")[0]
        seen[call] = seen.get(call, 0) + 1
        again = f"-{seen[call]}" if seen[call] > 1 else ""
        first = s.text(f"{call}-first{again}.rc").strip() if re.fullmatch(r"[\w-]+", call) else None
        if first != "13" and not (first == "5" and READS.fullmatch(line)):
            raise Unreadable(f"{s.name}/display-waits.txt names a call that wasn't refused: {quoted(line)}")
        s.notes.append(f"asked twice, macOS waited for the display: {line}")


def judge(root, name, overrides, step_error, pid, level="vm"):
    """The scenario's entry for result.json and the app's pid after it."""
    s = Scenario(root, name, overrides, level)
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
        elif (root / name / "recovered.json").is_file():
            pid = s.load("recovered.json").get("pid") or pid
        display_waits(s)
        {**SCENARIOS, **PROMPTS}[name](s)
    except Stop:
        pass
    except Unreadable as problem:
        error = error or str(problem)
    # A step that stopped is an ERROR, whatever its half-saved files say. Once a
    # check has failed, a file that is missing because of it doesn't hide that.
    broken = any(c["status"] == "failed" for c in s.checks)
    status = "error" if step_error or (error and not broken) else "failed" if broken else "passed"
    entry = {"name": name, "status": status, "seconds": seconds, "checks": s.checks, "evidence": evidence(root, name)}
    if s.notes:
        entry["notes"] = s.notes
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
        # A test server's own file and a client's, with their keys, and what a ready line has to pair with.
        # Not the build's output, which can quote sources.
        files = [p for p in root.rglob("*") if p.is_file() and not p.is_symlink() and p.relative_to(root).parts[0] != "setup"]
        s.check("no-server-secrets", sorted(str(p.relative_to(root)) for p in files if p.name in ("test-server.json", "device.key") or b'"pairingCode' in p.read_bytes()), [])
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
    unknown = [n for n in asked if n not in SCENARIOS and n not in PROMPTS]
    if unknown or not asked:
        p.error(f"unknown scenarios: {unknown}")
    overrides = {}
    for name, value in args.expect:
        try:
            overrides[name] = json.loads(value)
        except ValueError:
            overrides[name] = value
    step_errors = dict(args.step_error)

    def why(name):
        if args.level == "vm":
            return "not asked for"
        for names, reason in ((STAND_IN, "needs the stand-in"), (TYPES, "types into a login shell"), (SAVES, "saves Projects in Batty Beta and brings it to the front")):
            if name in names:
                return "only in the VM: " + reason
        if name in BY_NAME:
            return "not asked for: restarts the test server, only by name"
        return "not asked for" + (": takes two minutes, --full runs it" if name in SLOW else "")
    not_run = [{"name": n, "why": why(n)} for n in SCENARIOS if n not in asked]
    not_run += [{"name": n, "why": w} for n, w in LATER]
    entries, checks, problems = [], [], []
    if args.error:
        problems.append(args.error)
        not_run = [{"name": n, "why": "the run stopped before it"} for n in asked] + not_run
    else:
        # Each group starts with a launch of its own, which says the app's pid.
        for step, group in (("launch", STAND_IN), ("server", {**REAL, **PROMPTS})):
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
                stop = step_errors.get(name)
                try:
                    if not stop and (reason := left_out(args.results, name, pid)):
                        not_run.insert(0, {"name": name, "why": reason, "asked": True})
                        continue
                except Unreadable as problem:
                    stop = str(problem)
                entry, pid = judge(args.results, name, overrides, stop, pid, args.level)
                entries.append(entry)
        checks, problem = run_checks(args.results, overrides)
        if step_errors.get("collect") or problem:
            problems.append(step_errors.get("collect") or problem)

    every = [c for e in entries for c in e["checks"]] + checks
    failed = [c for e in entries if e["status"] == "failed" for c in e["checks"] if c["status"] == "failed"]
    failed += [c for c in checks if c["status"] == "failed"]
    problems += [f"{e['name']}: {e['error']}" for e in entries if e["status"] == "error"]
    problems += [f"--expect names no check that ran: {n}" for n in overrides if n not in {c["id"] for c in every}]
    if not entries and not problems:
        problems.append("nothing was tested: " + "; ".join(f"{one['name']}: {one['why']}" for one in not_run if one.get("asked")))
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
        for note in entry.get("notes", []):
            print(f"        note: {quoted(note, 300)}")
        for c in entry["checks"]:
            if c["status"] == "known":
                print(f"        {c['id']}: known failure, {c['known']}")
            if c["status"] == "failed":
                print(f"        {c['id']}: expected {quoted(c['expected'])}, got {quoted(c['actual'])}")
    for one in not_run:
        if one.get("asked"):
            print(f"NOT RUN {one['name']}: {quoted(one['why'], 300)}")
    line = "CHECK REMOTE" if args.level == "vm" else "CHECK REMOTE-BETA"
    print(f"{line}: {status.upper()} ({detail}; {left})")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
