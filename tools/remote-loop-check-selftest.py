#!/usr/bin/env python3
"""Offline cases for tools/remote-loop-check.py (#1251). No VM, no network.

    python3 -I tools/remote-loop-check-selftest.py [path/to/remote-loop-check.py]

Starts from a run that passes and breaks one thing at a time, so each case
shows that the checker notices exactly that.
"""

import contextlib
import importlib.util
import io
import json
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
target = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "remote-loop-check.py"
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("remote_loop_check", target)
rlc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rlc)

STAND_IN = "servers,list,refused,attach,observe,detach,off"
ASKING = "requests,changes,no-client,close-keeps,child-request,show,terminal-show-front,split,split-wait,tab-new,view,focus,dev-servers,session-new,closes,bells"
UNSHOWN = "unshown,unshown-elsewhere,unshown-ended,unshown-many"
RELAUNCHED = "project-relaunch-elsewhere,project-relaunch-closed,project-relaunch-ended,project-relaunch-away"
RUNNING = f"project-save,project-open,project-start,project-again,project-relaunch,{RELAUNCHED},project-ended,project-frozen,project-dropped,project-twice,project-elsewhere,project-ended-tab,project-detach,project-arranged,project-arranged-both,project-arranged-away,project-added,project-reconnect-held,project-end,project-end-frozen,project-commands,server-restart,project-server-restart"
REAL = f"create,drop,half-open,half-open-path,relaunch,relaunch-quick,{ASKING},{UNSHOWN},child,modes-late,control-named,needs-you,needs-you-alone,ended,server-back,{RUNNING},server-gone,view-only"
ALL = f"{STAND_IN},{REAL}"
D, E = "uitest-disconnected", "uitest-controlled-elsewhere"
cases = 0


def app_restarts(text):
    """Every scenario of remote-loop-scenarios.zsh, and whether it quits the app, also through a function."""
    text = re.sub(r"(?m)(^|[ \t])#.*", "", text)
    # A function goes on to the next one: some of them end in the middle of a line.
    parts = re.split(r"^(?:function[ \t]+|(?=[\w-]+[ \t]*\(\)))([\w-]+)[ \t]*(?:\(\))?", text, flags=re.M)
    bodies = dict(zip(parts[1::2], parts[2::2]))
    dispatchers = [bodies.pop("real_scenario"), bodies.pop("project_scenario")]
    quits = {"quit_app"}

    def calls(body):
        return re.search(rf"(?:^|&&|\|\||[;{{(]|\b(?:then|do|else|if|elif|while|until)\b)[ \t]*(?:![ \t]*)?(?:{'|'.join(quits)})(?![\w-])", body, re.M) is not None

    while more := {name for name, body in bodies.items() if name not in quits and calls(body)}:
        quits |= more
    return {name: calls(body) for inside in dispatchers for name, body in re.findall(r"^  ([a-z-]+)\)(.*?)(?=^  \S+\)|^  esac)", inside, re.M | re.S)}


SCRIPT = (HERE / "remote-loop-scenarios.zsh").read_text()
FOUND = app_restarts(SCRIPT)
RESTARTING = {name for name, quits in FOUND.items() if quits}

# A signal ends it as `exit` does, so that the folder goes.
for ending in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(ending, lambda number, _: sys.exit(128 + number))
results = tempfile.TemporaryDirectory(prefix="remote-loop-check-selftest.")
on_disk_now = {}


def tree(tabs, active=None):
    pane = {"id": "P1", "activeTabID": active or tabs[-1], "isFocused": True, "tabs": [{"id": t, "title": "~" if t == "T0" else "uitest-remote-ready"} for t in tabs]}
    return {"pid": 1, "windows": [{"id": "W1", "selectedSessionID": "S1", "sessions": [{"id": "S1", "root": {"leaf": {"pane": pane}}}]}]}


def halves(left, right, direction="vertical"):
    """A Split as `list --json` has it."""
    return {"split": {"direction": direction, "left": left, "right": right}}


def split_tree(*tabs, session="S1"):
    """The asking Tab's Session with the Pane of `batty pane split` below it."""
    found = tree(["T0", "T1"])
    pane = {"id": "P4", "activeTabID": "T4", "tabs": [{"id": t, "title": "./run.sh"} for t in tabs or ["T4"]]}
    sessions = found["windows"][0]["sessions"]
    if session != "S1":
        sessions.append({"id": session, "root": {"leaf": {"pane": pane}}})
    else:
        sessions[0]["root"] = halves(sessions[0]["root"], {"leaf": {"pane": pane}})
    return found


def view_tree(*ids, **fields):
    """The asking Tab's Session with the views `ids` beside it."""
    found = split_tree()
    leaves = [{"leaf": {"pane": {"id": one, "kind": "git-status", "isFocused": False, "tabs": [], **fields}}} for one in ids or ["V9"]]
    found["windows"][0]["sessions"][0]["root"]["split"]["right"] = leaves[0] if len(leaves) == 1 else halves(*leaves)
    return found


def with_focus(tree, pane):
    """The same tree with the focus in that Pane."""
    def visit(node):
        for value in node if isinstance(node, list) else node.values() if isinstance(node, dict) else ():
            visit(value)
        if isinstance(node, dict) and "tabs" in node:
            node["isFocused"] = node["id"] == pane
    visit(tree)
    return tree


SPLIT_ID = {"paneID": "S9", "tabID": "S9", "terminalID": "S9", "created": True}
RANG = {"id": "B5", "tabID": "T4", "title": "run.sh exited 3", "repeatCount": 1}


def two_splits(*tabs):
    """The asking Tab's Session with a Pane for each of `tabs`."""
    found = tree(["T0", "T1"])
    session = found["windows"][0]["sessions"][0]
    for n, tab in enumerate(tabs or ("T4", "T5"), 4):
        pane = {"id": f"P{n}", "activeTabID": tab, "tabs": [{"id": tab, "title": "./run.sh"}]}
        session["root"] = halves(session["root"], {"leaf": {"pane": pane}})
    return found


SAID = {"exit": 0, "stdout": "", "stderr": "", "seconds": 0.1}


def focus_tree(hidden=None, focused="P1", nested=True):
    """The asking Tab's Pane, and two Panes of its program: the second beside the first, or the first beside the asking one."""
    found = tree(["T0", "T1"])
    root = found["windows"][0]["sessions"][0]["root"]
    new = [{"leaf": {"pane": {"id": f"P{n}", "activeTabID": f"T{n}", "tabs": [{"id": f"T{n}", "title": "sleep"}]}}} for n in (4, 5)]
    both = halves(root, halves(*new)) if nested else halves(halves(root, new[1]), new[0])
    found["windows"][0]["sessions"][0]["root"] = both
    for pane in (root["leaf"]["pane"], *(one["leaf"]["pane"] for one in new)):
        pane.update(isHidden=pane["id"] == hidden, isFocused=pane["id"] == focused)
    return found


def listing(**changed):
    """The stand-in's five terminals; `changed` maps short names to fields."""
    rows = {name: {"id": f"uitest-{name}", "server": "UITest Server", "attention": "none", "state": "running", "controlled": False, "controlledHere": False}
            for name in ("needs-you", "disconnected", "agent", "controlled-elsewhere", "ended")}
    rows["needs-you"].update(attention="question", disconnected=True)
    rows["disconnected"]["disconnected"] = True
    rows["controlled-elsewhere"]["controlled"] = True
    for name, fields in changed.items():
        rows[name.replace("_", "-")].update(fields)
    return {"terminals": list(rows.values()), "errors": []}


def reply(terminal, tab, role):
    return {"server": "UITest Server", "terminalID": terminal, "sessionID": "S1", "paneID": "P1", "tabID": tab, "role": role}


def refusal(kind, message="off"):
    return {"error": {"kind": kind, "category": "other", "message": message}}


# The end of its Project can close a holder's stream before its guard ends it.
HOLDER_ENDED = {"holder-kept.txt": "controls\n", "holder.txt": "controls\nended: Socket is not connected\n"}
HELD = {"controlled": True, "controlledHere": True, "disconnected": None}


def mine(tab="T1", id="r1", **fields):
    """`remote list` with one terminal of a real server."""
    return {"terminals": [{"id": id, "state": "running", "controlledHere": True, "own": True, "openTabID": tab, **fields}], "errors": []}


def on_servers(*tabs, server="test-loop-loop", also=()):
    """`remote list` with the terminals of `tabs` on the asking one's server, and `also` with a server each."""
    return {"terminals": [mine(tab, id, server=on)["terminals"][0] for tab, id, on in [*((*one, server) for one in tabs), *also]], "errors": []}


def belfry_list(*ids):
    return json.dumps([{"id": i} for i in ids])


def drawn(lines, controller=True):
    """What a Tab shows after `lines` lines, and what its client answers."""
    files = {"said.json": {"lines": lines}, "screen.json": {"tabID": "T1", "lines": [f"loop-{n}" for n in range(1, lines + 1)] + [""]}}
    if controller:
        files |= {"cursor.json": {"row": lines + 1, "column": 1, "rows": 40, "columns": 120}, "stray.json": {"text": ""}}
    return files


def log(category, text):
    return f"2026-12-23 23:11:21.565 Df Batty[1:2] [co.sstools.Batty.beta:{category}] x terminal r1 {text}\n"


UNREACHABLE = {"terminals": [], "errors": [{"server": "test-loop-loop", "error": {"kind": "unreachable"}}]}


MAC = {"app": "Batty/1.7.0", "mac": "studio"}
WHERE = {"sessionID": "S1", "paneID": "P1", "tabID": "T1"}


def ran(answer, code=0, seconds=0.1):
    """One `batty ... --json` in the remote terminal."""
    return {"exit": code, "stdout": json.dumps(answer), "stderr": "", "seconds": seconds}


def server_reply(id_, port, kind, **fields):
    """What `batty server start --json` or `serve --json` prints."""
    return ran({"serverID": id_, "terminalPaneID": id_, "port": port, "kind": kind, "state": "listening", "pageURL": None, "opened": False, **fields})


def no(status, code, seconds=0.1, **fields):
    return ran({"status": status, "exitCode": code, "message": f"it is {status}", **fields}, code, seconds)


def printed(id, *lines, **fields):
    """The answer of `pane output`."""
    return ran({"paneID": id, "tabID": id, "terminalID": id, "state": "exited" if fields else "running", **fields, "lines": ["Welcome", *lines], "truncated": False})


def showed(*entries, changed=False, code=0):
    """The answer of `terminal show`: an entry for each terminal."""
    return ran({"changed": changed, "terminals": list(entries), "answeredBy": MAC}, code)


NOBODY = no("noClient", 3, message="No Batty controls this terminal.")
HERE_STATUS = {"state": "ok", "exitCode": 0, "client": {"answers": True, "status": "ok", **MAC, "verbs": ["id", "session info"]}}
NO_STATUS = ran({"state": "noClient", "exitCode": 3, "message": "batty: No Batty controls this terminal.", "client": {"answers": False, "status": "noClient"}}, 3)
NO_PING = {"exit": 3, "stdout": "", "stderr": "batty: No Batty controls this terminal.\n", "seconds": 0.1}
BUSY = no("busy", 4, answeredBy=MAC)
NOT_THERE = "there is no terminal with that id on this server"
UNKNOWN = f"Batty on studio couldn't do it: {NOT_THERE}."
NONE_LEFT = f"Batty on studio couldn't do it: no-such-terminal-1: {NOT_THERE}; no-such-terminal-2: {NOT_THERE}."
OWN_ENTRY = {"terminalID": "r1", "state": "shown", "tabID": "T1", "paneID": "P1", "role": "controller"}
OWN_FRONT = {**OWN_ENTRY, "focused": True}
CHILD_ENTRY = {"terminalID": "r2", "state": "opened", "tabID": "T4", "paneID": "P1", "role": "controller", "focused": True}
NO_ENTRY = {"terminalID": "no-such-terminal", "state": "notShown", "reason": "notListed", "message": NOT_THERE}
DONE, NOT_SENT, DETACHED = ("answered", "done", None), ("notSent", "noClient", None), ("cancelled", "pending", "detached")


def on_belfry(*requests, controlled=True):
    """`belfry-beta info --json`: requests q1, q2, ... as (stage, answer, reason)."""
    records = [{"id": f"q{n}", "kind": "batty/1", "stage": stage, **{k: v for k, v in (("answer", answer), ("reason", reason)) if v}}
               for n, (stage, answer, reason) in enumerate(requests, 1)]
    controller = {"controlled": True, "accepts": ["open/1", "batty/1"], "app": MAC["app"]} if controlled else {"controlled": False, "accepts": []}
    return {"id": "r1", "clientRequests": {"terminal": "r1", "controller": controller, "requests": records}}


def elsewhere(asking=("T0", "T1")):
    """The asking Session, and in front of it another one with a Tab of this Mac."""
    local = {"id": "local-tab", "title": "loop-elsewhere-1", "workingDirectory": "/x/loop-elsewhere-1"}
    window = tree(list(asking))["windows"][0]
    other = {"id": "local-session", "name": "Session 2", "path": "/x/loop-elsewhere-1", "root": {"leaf": {"pane": {"id": "local-pane", "tabs": [local]}}}}
    return {"pid": 1, "windows": [{**window, "selectedSessionID": "local-session", "sessions": [*window["sessions"], other]}]}


NOTE = "Only this terminal's Session is listed. The user's other Sessions aren't available from here, by any route."


def told(note=NOTE, **changed):
    """What `list` and `session info` say in the terminal."""
    pane = {"id": "P1", "kind": "terminal", "isHidden": False, "otherTabs": 1, "tabs": [{"id": "T1", "title": "Tab", "isActive": True}], **changed}
    return ran({"id": "S1", "name": "Session", "panes": [pane], "note": note, "answeredBy": MAC})


def edited(changed=True, **fields):
    """The answer of a verb that changes the asking Session."""
    return ran({"sessionID": "S1", "changed": changed, **fields, "answeredBy": MAC})


def looked(title="uitest-remote-ready", other="Batty", **fields):
    """The asking Session with these fields, and one more behind it."""
    found = tree(["T0", "T1"])
    window = found["windows"][0]
    window["sessions"][0] |= {"name": "Session 1", "path": "/x/loop-front-1", **fields}
    window["sessions"][0]["root"]["leaf"]["pane"]["tabs"][1]["title"] = title
    window["sessions"].append({"id": "S2", "name": other, "root": {"leaf": {"pane": {"id": "P2", "tabs": [{"id": "T9", "title": "~"}]}}}})
    return found


SET = {"name": "Loop Session", "muted": True, "reminder": {"id": "M1"}, "background": {"effectiveSource": "session", "ownTerminalOpacity": 80}}


def changing():
    look = {"color": "teal", "symbol": "music", "symbolName": "music.note", "themeDark": "Nord", "themeLight": "Nord"}
    bells = {"entries": [{"id": "B0", "tabID": "T0", "sessionID": "S1"}]}
    return {
        "ids.json": {"terminal": "r1", "tab": "T1", "session": "S1"}, "before.json": looked(), "during.json": looked("Loop Tab", **SET), "after.json": looked(name="loop-front-1"),
        "renamed.json": edited(name="Loop Session"), "look.json": edited(**look), "look-again.json": edited(False, **look), "titled.json": edited(title="Loop Tab"),
        "background.json": edited(), "muted.json": edited(muted=True), "reminded.json": edited(reminder={"id": "M1", "note": "Loop Reminder"}),
        "reminders.json": ran({"reminders": [{"id": "M1", "note": "Loop Reminder"}], "answeredBy": MAC}), "cancelled.json": edited(id="M1", result="cancelled"),
        "unmuted.json": edited(muted=False), "background-reset.json": edited(), "title-reset.json": edited(), "look-reset.json": edited(), "look-reset-again.json": edited(False),
        "name-reset.json": edited(), "server-half.json": on_belfry(*[DONE] * 7), "server.json": on_belfry(*[DONE] * 8), "bells-before.json": bells, "bells.json": bells,
        "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}, "close-front.json": {"tabID": "T0"}}


def saving():
    """`project-save`: once with the Session's local Tab T0, and once after it has gone."""
    name, other = "Remote Loop save 1", {"id": "J1", "name": "Batty", "look": {"color": "blue"}}

    def project(color, ident="J2", name=name, folder="/x/save/work"):
        return {"id": ident, "name": name, "shared": False, "isOpen": ident == "J2", "paneCount": 1, "rootPath": folder,
                "look": {"color": color, "tabCount": 1}}
    mixed = project("blue", "J3", "Remote Loop mixed 1")
    symbol = "point.3.filled.connected.trianglepath.dotted"
    after = project("teal", folder="/x/save/work/moved")
    after["look"]["symbolName"] = symbol
    left_out = "1 Tab of this Session isn't on test-loop-loop, so it was left out, and the Session doesn't belong to the new Project"
    end = looked()
    end["windows"][0]["sessions"][0]["name"] = name
    end["windows"][0]["sessions"][0]["root"]["leaf"]["pane"]["tabs"].pop(0)
    bells = {"entries": [{"id": "B0", "tabID": "T0", "sessionID": "S1"}]}
    said = {"color": "amber", "symbolName": "envelope.fill", "storedOn": "this-mac"}
    return {
        "ids.json": {"terminal": "r1", "tab": "T1", "frontTab": "T0", "session": "S1", "project": name, "mixed": mixed["name"], "folder": "/private/x/save/work"},
        "before.json": looked(), "after.json": end, "projects-before.json": {"projects": [other]}, "projects-created.json": {"projects": [other, mixed, project("amber")]},
        "projects-after.json": {"projects": [other, mixed, after]}, "projects-mixed.json": {"projects": [other, mixed]}, "mixed-list.json": looked(),
        "mixed.json": ran({"created": True, "changed": True, "name": mixed["name"], "storedOn": "this-mac", "warnings": [left_out]}),
        "close-front.json": {"tabID": "T0"}, "created.json": ran({"created": True, "changed": True, "name": name, **said}),
        "known.json": ran({"projects": [{"id": "J3", "name": mixed["name"]}, {"id": "J2", "name": name}], "server": "test-loop-loop"}),
        "taken.json": no("failed", 4, message="Batty on studio couldn't do it: a Project with that name exists; nothing was saved"),
        "edited.json": ran({"created": False, "changed": True, "color": "teal", "rootPath": "/private/x/save/work/moved"}), "edited-again.json": ran({"created": False, "changed": False}),
        "symbol.json": ran({"created": False, "changed": True, "symbolName": symbol}), "symbol-shown.json": ran({"id": "S1", "symbol": symbol}),
        "stranger.json": no("invalid", 4, field="target", message="Batty on studio refused `target`. A program in this terminal can only edit the Project that its own Session belongs to"),
        "server.json": on_belfry(*[DONE] * 8), "bells-before.json": bells, "bells.json": bells,
        "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}}


def asking():
    opened = {"tabID": "T1", "paneID": "P1", "sessionID": "S1", "terminalID": "r1", "role": "controller"}
    listed_child = {"terminals": [mine()["terminals"][0], {"id": "r2", "state": "running", "controlledHere": False}], "errors": []}
    invalid = no("invalid", 4, field="session", answeredBy=MAC)
    ident_ = ran({**WHERE, "server": "test-loop-loop", "answeredBy": MAC})
    shown_, alone = tree(["T0", "T1", "T4"]), tree(["T0", "T1"])
    beside = with_focus(two_splits("T5"), "P4")
    shows = {"open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "child": "r2"}, "created.json": {"exit": 0}, "listed.json": listed_child,
             "before.json": alone, "quiet.json": alone, "during.json": shown_, "again-list.json": shown_, "child-left.json": listed_child,
             "several-before.json": alone, "several-during.json": beside, "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
             "close-child.json": {"tabID": "T4"}, "close-several.json": {"tabID": "T5"},
             "terminated-child.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None}}
    return {
        "requests": {
            "ids.json": {"terminal": "r1", "tab": "T1", "otherTab": "local-tab", "folder": "loop-elsewhere-1", "work": "/x/first/work"}, "this-mac.json": MAC,
            "id.json": ident_, "status.json": ran(HERE_STATUS), "ping.json": {"exit": 0, "stdout": "batty: Batty 1.7.0 on studio takes requests from this terminal\n", "stderr": "", "seconds": 0.1},
            "belfry-attach.json": {"exit": 1, "stdout": "", "stderr": "batty: `belfry attach` starts a terminal on another machine. Use `batty terminal show <id> --split right`.\n", "seconds": 0.1},
            "list.json": told(), "info.json": told(), "other.json": invalid, "nowhere.json": invalid,
            "backgrounds.json": ran({"images": [], "note": "Batty hasn't loaded its Background Sets.", "answeredBy": MAC}),
            "reminders.json": ran({"reminders": [], "answeredBy": MAC}), "notify.json": ran({**WHERE, "bellID": "B1", "result": "recorded", "answeredBy": MAC}),
            "here.json": elsewhere(), "here-reminders.json": {"reminders": [{"id": "M9", "sessionID": "local-session"}]},
            "here-backgrounds.json": {"images": [{"set": "My Images", "source": "myImages", "title": "Pink umbrella", "digest": "606c18"}]},
            "bells.json": {"entries": [{"id": "B1", "tabID": "T1", "sessionID": "S1", "title": "Remote loop", "body": "from a remote terminal"}]},
            "cleared.json": {"cleared": 1}, "bells-after.json": {"entries": []}, "server.json": on_belfry(*[DONE] * 8),
            "close.json": {"tabID": "local-tab"}, "after.json": tree(["T0", "T1"])},
        "changes": changing(), "project-save": saving(),
        "no-client": {
            "open.json": opened, "shown.json": ident_, "close.json": {"tabID": "T1"}, "unshown.json": NOBODY, "attach.json": {**opened, "tabID": "T2", "role": "observer"},
            "unshown-status.json": NO_STATUS, "unshown-ping.json": NO_PING,
            "observed.json": NOBODY, "observed-change.json": NOBODY, "server.json": on_belfry(DONE, *[NOT_SENT] * 5, controlled=False),
            "close-observer.json": {"tabID": "T2"}, "again.json": {**opened, "tabID": "T3"}, "back.json": ran({**WHERE, "tabID": "T3", "answeredBy": MAC}),
            "close-again.json": {"tabID": "T3"}, "terminated.json": {"closedTabID": None}},
        "child-request": {
            "ids.json": {"parentTab": "T1", "child": "r2"}, "created.json": {"exit": 0}, "unshown.json": NOBODY, "attach.json": {**opened, "tabID": "T2", "role": "observer"},
            "observed.json": NOBODY, "server.json": on_belfry(NOT_SENT, NOT_SENT, controlled=False), "parent.json": ident_, "terminate.json": {"closedTabID": "T2"}},
        "show": {
            **shows, "unknown.json": ran({"status": "failed", "exitCode": 4, "message": UNKNOWN}, 4),
            "itself.json": showed(OWN_FRONT), "none-left.json": no("failed", 4, message=NONE_LEFT), "partly.json": showed(OWN_FRONT, NO_ENTRY, code=14),
            "too-many.json": {"exit": 1, "stdout": "", "stderr": "batty: at most 8 terminals at a time\n", "seconds": 0.1},
            "too-many-before.json": on_belfry(*[DONE] * 4), "too-many-after.json": on_belfry(*[DONE] * 4), "child-itself.json": no("noClient", 3, message="No Batty controls this terminal. Ask the user to open this terminal in Batty, or to take control of it there."),
            "shown.json": showed(CHILD_ENTRY, changed=True), "again.json": showed({**CHILD_ENTRY, "state": "shown"}),
            "during-remote.json": {"terminals": [mine()["terminals"][0], mine("T4", "r2", own=False)["terminals"][0]], "errors": []},
            "several.json": showed({**CHILD_ENTRY, "tabID": "T5", "paneID": "P4"}, NO_ENTRY, OWN_ENTRY, changed=True, code=14)},
        "terminal-show-front": {
            "open.json": opened, "ids.json": shows["ids.json"], "created.json": {"exit": 0}, "listed.json": listed_child, "before.json": elsewhere(),
            "shown.json": showed(CHILD_ENTRY, changed=True), "during.json": shown_, "cursor.json": {"row": 3, "column": 1, "rows": 40, "columns": 120}, "stray.json": {"text": ""},
            "during-remote.json": {"terminals": [mine()["terminals"][0], mine("T4", "r2", own=False)["terminals"][0]], "errors": []},
            "again-before.json": elsewhere(("T0", "T1", "T4")), "again.json": showed({**CHILD_ENTRY, "state": "shown"}),
            "again-during.json": {**elsewhere(("T0", "T1", "T4")), "windows": [{**elsewhere(("T0", "T1", "T4"))["windows"][0], "selectedSessionID": "S1"}]},
            "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]}, "close-front.json": {"tabID": "local-tab"}, "close-earlier.json": {"tabID": "local-tab-1"},
            "close-child.json": {"tabID": "T4"}, "terminated-child.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None}},
        "split": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "split": "S9"}, "ran.json": {"inFolder": True, "hasTerminal": True},
            "created.json": ran({"paneID": "S9", "tabID": "S9", "terminalID": "S9", "created": True, "answeredBy": MAC}),
            "during-remote.json": {"terminals": [mine()["terminals"][0], mine("T4", "S9")["terminals"][0]], "errors": []},
            "before.json": tree(["T0", "T1"]), "during.json": split_tree(), "after.json": split_tree(), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "output-running.json": printed("S9", "loop-started"), "output-not-its-own.json": no("notFound", 4),
            "output-ended.json": printed("S9", "loop-started", "loop-ended", exitCode=7),
            "running.json": ran({"paneID": "S9", "state": "running"}), "still-runs.json": no("running", 4), "not-its-own.json": no("notFound", 4), "unknown.json": no("notFound", 4),
            "waited.json": ran({"paneID": "S9", "waitResult": "exited", "exitCode": 7}, 9), "ended.json": ran({"paneID": "S9", "state": "exited", "exitCode": 7}),
            "closed.json": ran({"paneID": "S9", "ended": False, "closed": True, "closedTabIDs": ["S9"]}), "left.json": tree(["T0", "T1"]),
            "terminated-split.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None}},
        "split-wait": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "split": "S9", "splitTab": "T4", "late": "S8", "lateTab": "T5"},
            "timed-out.json": ran({**SPLIT_ID, "paneID": "S8", "waitResult": "timedOut"}, 10), "running.json": ran({"paneID": "S8", "state": "running"}),
            "output-running.json": printed("S8", "loop-late-started"), "output-ended.json": printed("S8", "loop-late-started", "loop-late-ended", exitCode=3),
            "waited.json": ran({**SPLIT_ID, "waitResult": "exited", "exitCode": 3}, 9), "late-waited.json": ran({"paneID": "S8", "waitResult": "exited", "exitCode": 3}, 9),
            "before.json": tree(["T0", "T1"]), "during.json": two_splits(), "after.json": two_splits(), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}, RANG]},
            "close-split.json": {"tabID": "T4"}, "close-late.json": {"tabID": "T5"}, "close-front.json": {"tabID": "T9"},
            "terminated-split.json": {"closedTabID": None}, "terminated-late.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None}},
        "view": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "view": "V9"},
            "created.json": ran({"paneID": "V9", "created": True, "answeredBy": MAC}), "again.json": ran({"paneID": "V9", "created": False, "answeredBy": MAC}),
            "before.json": tree(["T0", "T1"]), "during.json": view_tree(), "still.json": view_tree(), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "state.json": no("notFound", 4), "closed.json": ran({"paneID": "V9", "ended": False, "closed": True}), "left.json": tree(["T0", "T1"]),
            "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "focus": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "first": "S8", "firstTab": "T4", "second": "S9", "secondTab": "T5"},
            "first.json": ran({**SPLIT_ID, "paneID": "S8", "tabID": "S8", "terminalID": "S8"}), "second.json": ran(SPLIT_ID), "unknown.json": no("invalid", 4),
            "before.json": tree(["T0", "T1"]), "during.json": focus_tree(), "during-remote.json": {"terminals": []},
            "hide.json": SAID, "hidden.json": focus_tree(hidden="P4"), "show.json": SAID, "shown.json": focus_tree(),
            "focus.json": {**SAID, "exit": 4, "stderr": "batty: the focus stays. To get the user's attention, use `batty-beta notify --title <text>`."}, "focused.json": focus_tree(),
            "focus-unknown.json": {**SAID, "exit": 4}, "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "closed-second.json": ran({"ended": True, "closed": True}), "closed-first.json": ran({"ended": True, "closed": True}),
            "left.json": tree(["T0", "T1"]), "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "dev-servers": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "served": "S8", "servePort": 4001, "started": "S9", "port": 4002},
            "served.json": server_reply("S8", 4001, "static", waitResult="listening"), "started.json": server_reply("S9", 4002, "terminal", waitResult="listening"),
            "page-served.json": {"answers": True, "isOurs": True}, "page-started.json": {"answers": True, "isOurs": True}, "outside.json": {"status": "403"},
            "again.json": server_reply("S8", 4001, "static", reused=True), "taken.json": no("portInUse", 4, message="port 4002 is in use on loop by server S9 (loop-dev)"),
            "listed.json": ran({"servers": [{"serverID": "S8", "port": 4001, "state": "listening"}, {"serverID": "S9", "port": 4002, "state": "listening"}, {"serverID": "S1", "port": 1, "state": "listening"}]}),
            "waited.json": ran({"waitResult": "listening", "server": {"serverID": "S9"}}), "before.json": tree(["T0", "T1"]), "during.json": two_splits(),
            "during-remote.json": {"terminals": [{"id": "S8", "controlledHere": True}, {"id": "S9", "controlledHere": True}]},
            "stopped-served.json": ran({"serverID": "S8", "state": "stopped", "closedPaneIDs": ["S8"]}), "stopped-started.json": ran({"serverID": "S9", "state": "stopped", "closedPaneIDs": ["S9"]}),
            "gone-served.json": {"answers": False, "isOurs": False}, "gone-started.json": {"answers": False, "isOurs": False},
            "listed-after.json": ran({"servers": [{"serverID": "S9", "port": 4002, "state": "stopped"}]}), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "left.json": tree(["T0", "T1"]), "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "session-new": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "made": "S9", "madeTab": "T4", "folder": "/tmp/session-in-1"},
            "created.json": ran({**SPLIT_ID, "sessionID": "S2", "focused": False}), "no-wait.json": {**SAID, "exit": 1, "stderr": "batty: `--no-wait` can't be used in a remote terminal"},
            "before.json": tree(["T0", "T1"]), "during.json": split_tree(session="S2"), "during-remote.json": {"terminals": [{"id": "S9", "controlledHere": True}]},
            "on-server.json": {"id": "S9", "workingDirectory": "/private/tmp/session-in-1"}, "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "closed.json": ran({"ended": True, "closed": True}), "left.json": tree(["T0", "T1"]), "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "closes": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "made": "S9", "madeTab": "T4", "home": "T0"},
            "created.json": ran(SPLIT_ID), "during-remote.json": {"terminals": []}, "before.json": tree(["T0", "T1", "T4"], "T1"),
            "local.json": no("notFound", 4), "unknown.json": no("notFound", 4), "mixed.json": no("failed", 4, message="this Session also has other Tabs; ask the user to close it"),
            "still.json": tree(["T0", "T1", "T4"], "T1"), "own.json": no("failed", 4, message="the user's typing would go to another computer"),
            "after-own.json": tree(["T0", "T1", "T4"], "T1"), "own-on-server.json": {"id": "r1", "state": {"running": {}}},
            "other.json": ran({"tabID": "T4", "ended": False, "closed": True}), "other-on-server.json": {"id": "S9", "state": {"running": {}}},
            "left.json": tree(["T0", "T1"]), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "terminated-made.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None},
            "session-ids.json": {"session": "S2", "tab": "T4"}, "emptied.json": {"tabID": "T8"}, "closed-front.json": {"tabID": "T9"},
            "session-before.json": split_tree(session="S2"), "session-closed.json": ran({"sessionID": "S2", "closedPaneIDs": ["P4"], "closedTabIDs": ["T4"], "ended": False}),
            "session-left.json": tree(["T0", "T1"]), "session-on-server.json": {"id": "r2", "state": {"running": {}}}},
        "bells": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "made": "S9", "madeTab": "T4"},
            "created.json": ran(SPLIT_ID), "during-remote.json": on_servers(("T1", "r1"), ("T4", "S9")), "notify.json": ran({"tabID": "T4", "result": "recorded"}),
            "listed.json": ran({"entries": [{"id": "B1", "tabID": "T4", "title": "Remote loop", "body": "first row", "seen": False}], "others": 1}),
            "all.json": {"entries": [{"id": "B1", "tabID": "T4", "sessionID": "S1", "seen": False}, {"id": "B0", "tabID": "T0", "sessionID": "S1", "seen": False},
                                     {"id": "B7", "tabID": "T7", "sessionID": "S7", "seen": False}]},
            "during.json": tree(["T0", "T1", "T4"], "T1"), "other-session.json": no("invalid", 4), "cleared.json": ran({"marked": 1}),
            "after-clear.json": {"entries": [{"id": "B1", "tabID": "T4", "seen": True}, {"id": "B0", "tabID": "T0", "seen": False}, {"id": "B7", "tabID": "T7", "seen": False}]},
            "notify-again.json": ran({"tabID": "T4", "result": "recorded"}), "before-jump.json": tree(["T0", "T1", "T4"], "T1"),
            "jump.json": no("failed", 4), "after-jump.json": tree(["T0", "T1", "T4"], "T1"), "closed.json": ran({"ended": True, "closed": True}),
            "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "tab-new": {
            "open.json": opened, "ids.json": {"terminal": "r1", "tab": "T1", "front": "S8", "frontTab": "T4", "back": "S9", "backTab": "T5"},
            "front.json": ran({**SPLIT_ID, "paneID": "S8", "tabID": "S8", "terminalID": "S8"}), "back.json": ran(SPLIT_ID), "ran.json": {"back": True},
            "during-remote.json": {"terminals": [mine(tab, id)["terminals"][0] for tab, id in (("T1", "r1"), ("T4", "S8"), ("T5", "S9"))], "errors": []},
            "before.json": tree(["T0", "T1"]), "selected.json": tree(["T0", "T1", "T4"]), "during.json": tree(["T0", "T1", "T4", "T5"], "T4"),
            "after.json": tree(["T0", "T1", "T4", "T5"], "T4"), "bells.json": {"entries": [{"id": "B0", "tabID": "T0"}]},
            "front-waited.json": ran({"waitResult": "exited", "exitCode": 5}, 9), "back-waited.json": ran({"waitResult": "exited", "exitCode": 6}, 9),
            "closed.json": ran({"paneID": "S9", "ended": False, "closed": True, "closedTabIDs": ["S9"]}), "left.json": tree(["T0", "T1", "T4"]),
            "close-front.json": {"tabID": "T4"},
            "terminated-front.json": {"closedTabID": None}, "terminated-back.json": {"closedTabID": None}, "terminated.json": {"closedTabID": None}},
    }


def icon(*states):
    """The app's log lines about its button: (active, needsYou, tint)."""
    return "".join(f"2026-12-23 23:11:21.565 Df Batty[1:2] [co.sstools.Batty.beta:RemoteTerminalRegistry] icon: active={a} needsYou={n} disconnected=0 tint={t}\n"
                   for a, n, t in states)


CALM, ASKS, ALONE, ALONE_ASKS = (1, 0, "plain"), (2, 1, "accent"), (0, 0, "plain"), (1, 1, "accent")


def needing():
    child_ = {"id": "r2", "state": "running", "attention": "question", "controlledHere": False}
    bells = {"entries": [{"id": "B0", "tabID": "T0"}]}
    said, tagged = {"exit": 0, "stdout": "", "stderr": ""}, {"terminalID": "r1", "tags": ["loop-refresh"]}
    both = {"ids.json": {"terminal": "r1", "tab": "T1", "child": "r2"}, "created.json": {"exit": 0}, "asked.json": said, "cleared.json": said,
            "bells-before.json": bells, "bells.json": bells, "terminated-child.json": {"closedTabID": None}}
    two, one = tree(["T0", "T1"]), tree(["T0"])
    return {
        "needs-you": {**both, "asked-again.json": said, "refresh.json": tagged, "refresh-cleared.json": tagged, "refresh-again.json": tagged,
                      "remote.json": {"terminals": [mine()["terminals"][0], child_], "errors": []}, "before.json": two, "during.json": two, "after.json": two,
                      "icon-before.txt": icon(CALM), "icon.txt": icon(ASKS, CALM, ASKS, CALM)},
        "needs-you-alone": {**both, "terminated.json": {"closedTabID": "T1"}, "before.json": one, "after.json": one,
                            "icon-before.txt": icon(CALM), "icon.txt": icon(ALONE, ALONE_ASKS, ALONE)},
    }


def two_sessions():
    """The Session with the terminal's Tab, and in front of it one with a Tab of this Mac."""
    window = tree(["T0", "T1"])["windows"][0]
    front = {"id": "S2", "root": {"leaf": {"pane": {"id": "P2", "tabs": [{"id": "T9", "title": "~"}]}}}}
    return {"pid": 1, "windows": [{**window, "selectedSessionID": "S2", "sessions": [*window["sessions"], front]}]}


def bridge(tab, text):
    return f"2026-12-23 23:11:21.565 Df Batty Beta[1:2] [co.sstools.Batty.beta:RemoteTerminalBridge] tab {tab} server loop terminal r1 {text}\n"


def openings(at_once, count=12):
    """`count` Tabs that listen, so many at a time."""
    text = ""
    for first in range(0, count, at_once):
        group = [f"T{n}" for n in range(first, min(first + at_once, count))]
        text += "".join(bridge(t, "opening as controller (ifUncontrolled)") for t in group) + "".join(bridge(t, "live as controller (listening)") for t in group)
    return text





def unseen():
    ids = {"session": "S1", "front": "S2", "frontTab": "T9", "terminal": "r1", "tab": "T1"}
    info = {"id": "r1", "pid": 9, "columns": 120, "rows": 40, "observerCount": 0}
    held = {**info, "controller": "studio", "controlledBy": {"device": {"name": "studio", "keyHash": "aa"}}}
    others = {**held, "controlledBy": {"device": {"name": "studio", "keyHash": "bb"}}}
    away = mine(controlledHere=False)
    osc = {"id": "B1", "tabID": "T1", "source": "osc", "body": "loop needs you"}
    cli = {"id": "B2", "tabID": "T1", "source": "cli", "title": "Remote loop", "body": "nobody looked"}
    return {
        "close-keeps": {"ids.json": ids, "open.json": {"tabID": "T1"}, "close.json": {"tabID": "T1"}, "attach.json": {"tabID": "T2"}, "attached.json": tree(["T0", "T2"]),
                        "session-closed.json": {"sessionID": "S2"}, "after.json": tree(["T0"]), "terminated.json": {"closedTabID": None},
                        "closed.json": mine(None, controlledHere=False), "left.json": mine(None, controlledHere=False),
                        "server-before.json": held, "server-closed.json": info, "server-left.json": info,
                        "events.txt": log("RemoteTerminalBridge", "live as controller (rebuild)") * 2},
        "unshown": {"ids.json": ids, "before.json": two_sessions(), "after.json": two_sessions(), "server-before.json": held, "server-after.json": held, "server-unshown.json": held,
                    "remote.json": mine(), "shell.json": {"alive": True}, "notify.json": {"exit": 0, "stdout": "{}"},
                    "early.json": {"error": "tab T1 hasn't been shown since Batty was opened"}, "bells.json": {"entries": [cli, osc]},
                    "bells-after.json": {"entries": [cli, osc]}, "events.txt": log("RemoteTerminalBridge", "live as controller (listening)"), **drawn(4)},
        "unshown-elsewhere": {"ids.json": ids, "after.json": two_sessions(), "server-before.json": held, "taken.json": others, "server-after.json": {**others, "observerCount": 1},
                              "server-end.json": {**others, "observerCount": 1}, "remote.json": away, "shown-remote.json": away, "bells.json": {"entries": [osc]},
                              "holder.txt": "controls\n", "events.txt": log("RemoteTerminalBridge", "opening as observer")},
        "unshown-ended": {"ids.json": ids, "after.json": two_sessions(), "remote.json": mine(state="exited", exitCode=7, controlledHere=False), "show.rc": "0\n",
                          "answer-1.json": {"windows": [{"id": "W1", "selectedSessionID": "S1", "sessions": []}]}, "closed.json": {"tabID": "T1"}, "answer-6.json": tree(["T0"]),
                          "events.txt": log("RemoteTerminalBridge", "ended while away code=7"),
                          **{f"{stem}-took.json": {"seconds": 0.08} for stem in ("idle-1", "idle-2", "idle-3", "show", "closed", *(f"answer-{n}" for n in range(1, 7)))}},
        "unshown-many": {"ids.json": ids, "after.json": two_sessions(), "events.txt": openings(4),
                         "remote.json": {"terminals": [mine(f"T{n}", f"r{n}")["terminals"][0] for n in range(12)], "errors": []}},
    }


PATH_LOST = "".join(log("RemoteTerminalBridge", text) for text in ("server silent", "dropped; reconnect 1", "opening as controller", "live as controller (append(skip: 0))"))



def helper(*texts):
    return "".join(f"2026-12-27 02:29:35.530 Df Batty Beta[1:2] [co.sstools.Batty.beta:{text}\n" for text in texts)


CONNECTING = "GatewayClient] connecting to the Remote Terminals helper"
HELPER_FIRST = helper(CONNECTING, "GatewayMain] listening on x pid=41 version=1327.1", "GatewayClient] connected to the Remote Terminals helper pid=41 key ready=true")
HELPER_AGAIN = helper(CONNECTING, "GatewayService] a client came back", "GatewayClient] connected to the Remote Terminals helper pid=41 key ready=true")
# What the log said before #1327.
HELPER_LOST = helper(CONNECTING, 'GatewayClient] Remote Terminals helper connection: unavailable("The Remote Terminals helper didn\'t answer.")',
                     "GatewayClient] Remote Terminals helper attempt 1 failed; retrying in 1.0 s", "GatewayMain] listening on x pid=42 version=1317.1",
                     CONNECTING, "GatewayClient] connected to the Remote Terminals helper pid=42 key ready=true")


def real():
    two = tree(["T0", "T1"])
    three = tree(["T0", "T1", "T2"])
    opened = {"server": "test-loop-loop", "terminalID": "r1", "sessionID": "S1", "paneID": "P1", "tabID": "T1", "role": "controller"}
    seen = {**opened, "terminalID": "r2", "tabID": "T2", "role": "observer"}
    watched = {"id": "r2", "state": "running", "controlledHere": False, "openTabID": "T2"}
    unwatched = {**watched, "openTabID": None}
    one = mine()["terminals"][0]
    folders = {
        "create": {"open.json": opened, "info.json": {"pid": 9, "terminal": "r1", "folder": "/x/terminals/first/work"}, "on-server.json": belfry_list("r1"),
                   "remote.json": mine(), "after.json": two, "output.json": {"text": "loop-1\nloop-2\nloop-3\n"},
                   "events.txt": log("GatewayStreamRelay", "opening as controller accepts at 127.0.0.1"), **drawn(3)},
        "drop": {"events.txt": log("RemoteTerminalBridge", "dropped; reconnect 1") + log("RemoteTerminalBridge", "live as controller (append(skip: 0))"),
                 "away.json": UNREACHABLE, "before.json": two, "after.json": two, "remote.json": mine(),
                 "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), **drawn(7)},
        "half-open": {"noticed.json": {"noticed": True, "answered": True}, "ping.rc": "0\n", "before.json": two, "after.json": two, "remote.json": mine(),
                      "events.txt": log("RemoteTerminalBridge", "server silent") + log("RemoteTerminalBridge", "server answers again"),
                      "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), **drawn(10)},
        "half-open-path": {"events.txt": PATH_LOST, "before.json": two, "after.json": two, "remote.json": mine(),
                           "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), **drawn(13)},
        "modes-late": {"ids.json": {"terminal": "r1", "tab": "T1", "child": "r2"}, "editor.json": {}, "leave.json": {}, "attach.json": seen, "terminated-child.json": {},
                       "during.json": {"lines": ["editor-1", "editor-2", ""]}, "left.json": {"lines": ["loop-4", ""]},
                       "events.txt": log("RemoteTerminalBridge", "modes from the server before the replay") + log("RemoteTerminalBridge", "live as observer (rebuild)")},
        "control-named": {"ids.json": {"terminal": "r1", "tab": "T1", "child": "r2"}, "attach.json": seen, "holder.txt": "controls\n", "terminated-child.json": {},
                          "events.txt": log("RemoteTerminalBridge", "the server says who has control: held") + log("RemoteTerminalBridge", "the server says who has control: free")},
        "relaunch": {"before.json": two, "after.json": two, "remote.json": mine(), "info.json": {"terminal": "r1"}, "shell.json": {"alive": True},
                     "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), "output.json": {"text": "loop-1\nloop-2\n"}, **drawn(2)},
        "relaunch-quick": {"helper-first.txt": HELPER_FIRST, "helper-again.txt": HELPER_AGAIN, "before.json": two, "after.json": two, "remote.json": mine(),
                           "info.json": {"terminal": "r1"}, "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), **drawn(3)},
        **asking(),
        **unseen(),
        **needing(),
        "child": {"ids.json": {"parent": "r1", "child": "r2"}, "created.json": {"exit": 0}, "on-server.json": {"id": "r2", "parent": "r1"},
                  "listed.json": {"terminals": [one, unwatched], "errors": []}, "controller.json": refusal("not-own-terminal"), "attach.json": seen,
                  "remote.json": {"terminals": [one, watched], "errors": []}, "after.json": three, "terminate.json": {"closedTabID": "T2"},
                  "left.json": mine(), "left-tabs.json": two, **drawn(3, controller=False)},
        "ended": {"before.json": two, "after.json": two, "remote.json": mine(state="exited", exitCode=7, controlledHere=False),
                  "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), "close.json": {"tabID": "T1"}, "forgotten.json": belfry_list()},
        "server-back": {"events.txt": log("RemoteTerminalBridge", "the server answered; trying once") + log("RemoteTerminalBridge", "live as controller (append(skip: 0))"),
                        "away.json": UNREACHABLE, "before.json": two, "after.json": two, "remote.json": mine(),
                        "server-before.json": belfry_list("r1"), "server-after.json": belfry_list("r1"), **drawn(4)},
        "server-gone": {"ping.rc": "0\n", "remote.json": UNREACHABLE, "before.json": two, "after.json": two, "left.json": {"home": False, "shell": False}},
        "view-only": {"ready.json": {"permissions": ["observeOthers", "observeLocal"]}, "created.json": {"id": "r2"},
                      "listed.json": {"terminals": [unwatched], "errors": []}, "open.json": refusal("cant-create"), "controller.json": refusal("not-own-terminal"),
                      "attach.json": seen, "remote.json": {"terminals": [watched], "errors": []}, "after.json": three, "on-server.json": belfry_list("r2"),
                      "servers.json": {"servers": [{"name": "test-loop-view", "createDenied": True}]}, **drawn(3, controller=False)},
    }
    folders |= {**running(), "server-restart": restarting()}
    files = {f"{folder}/{name}": content for folder, inside in folders.items() for name, content in inside.items()}
    for file in [f for f in files if f.endswith(".json")]:
        files.setdefault(file.removesuffix(".json") + ".rc", "4\n" if "error" in files[file] else "0\n")
    files["ended/waited.rc"] = "0\n"
    files["server/app.json"] = {"pid": "300"}
    files["server/ready.json"] = {"instance": "test-loop-loop"}
    pid = 300
    for name in REAL.split(","):
        after = pid + 1 if name in RESTARTING else pid
        files[f"{name}/meta.json"] = {"pidBefore": str(pid), "pidAfter": str(after), "seconds": 9, "done": True}
        pid = after
    return files


SHELLS = ("Server", "Tests", "Shell")
PLACED = (("Server", "Tests"), ("Shell",))


def terms(names, first=1, start="s1", **states):
    """The server's terminals of the Project P: t1, t2, ... `states` maps a name to an exit code."""
    labels = {"belfry.project": "P", "batty.project": "P", **({"batty.start": start} if start else {})}
    return [{"id": f"t{n}", "description": name, "labels": labels, "state": {"exited": {"code": states[name]}} if name in states else {"running": {}}}
            for n, name in enumerate(names, first)]


def ran_there(found, run="run-1", connected=0):
    """`belfry-beta project status` and `list`."""
    slots = [{"slot": f"slot-{one['id']}", "terminal": one["id"], "title": one["description"], "state": next(iter(one["state"]))} for one in found]
    state = "running" if any("running" in one["state"] for one in found) else "ended"
    return {"id": run, "projectId": "P", "state": state, "slots": slots, "connected": [{}] * connected}, [*found, {"id": "other", "labels": {}, "state": {"running": {}}}]


def in_batty(found, watched=()):
    """`remote list`: each terminal in a Tab of its own."""
    rows = [{"id": one["id"], "description": one["description"], "labels": one["labels"], "openTabID": f"tab-{one['id']}", "controlledHere": one["id"] not in watched,
             "state": next(iter(one["state"])), **({"exitCode": one["state"]["exited"]["code"]} if "exited" in one["state"] else {})} for one in found]
    return {"terminals": [*rows, {"id": "other", "labels": {}, "openTabID": "tab-other", "controlledHere": True, "state": "running"}], "errors": []}


def project_list(session, *panes_):
    made = [{"leaf": {"pane": {"id": f"pane-{n}", "tabs": [{"id": f"{session}-{n}-{name}", "title": name} for name in names]}}} for n, names in enumerate(panes_)]
    window = tree(["T0"])["windows"][0]
    return {"pid": 1, "windows": [{**window, "selectedSessionID": session, "sessions": [*window["sessions"], {"id": session, "root": {"split": {"children": made}}}]}]}


def opened(session, attached=False, created=True):
    return {"name": "Remote Loop", "sessionID": session, "created": created, **({"attached": True} if attached else {})}


def inside_opened(created, focused=False):
    """The answer of `project open` in a remote terminal."""
    return ran({"id": "P", "name": "Remote Loop open 1", "created": created, "focused": focused})


def behind_front():
    """The Project's Session, with another one in front."""
    found = project_list("A", *PLACED)
    found["windows"][0]["selectedSessionID"] = "S1"
    return found


SENT = "2026-12-26 05:00:00.000 Df Batty[1:2] [co.sstools.Batty.beta:AppStateStore+ProjectEnd] end project p on test-loop-loop: sending, members 3\n"


def ending(state, ended=(), remaining=()):
    """`remote terminate --project --json`."""
    return {"server": "test-loop-loop", "project": "Remote Loop", "projectID": "P", "state": state, "ended": [{"id": one, "name": one} for one in ended],
            "remaining": [{"id": one, "name": one, **({"reason": why} if why else {})} for one, why in remaining]}


def ready_line(restarts=0, pid=500, **changed):
    return {"address": "127.0.0.1:47000", "port": 47000, "pin": "ab" * 32, "home": "/private/tmp/belfry-test-AbC123", "socket": "/private/tmp/belfry-test-AbC123/run/belfry.sock",
            "instance": "test-loop-restart", "pid": pid, "restarts": restarts, "lastStart": "restart" if restarts else "start", "keepsHome": False,
            "capabilities": ["testServer.handoff", "testServer.restart"], **changed}


def bridge_of(terminal, *said):
    return "".join(f"2026-12-26 09:00:0{n}.000 Df Batty Beta[1:2] [co.sstools.Batty.beta:RemoteTerminalBridge] tab T server test-loop-restart terminal {terminal} {text}\n" for n, text in enumerate(said))


GONE = ("dropped; reconnect 1 in 1 s as controller", "reconnect probe: state=gone", "stopped: gone")


def restarting():
    """Two restarts, each with two Tabs of their own."""
    files = {"ready-before.json": ready_line(), "ready-0.json": ready_line(), "ready.json": ready_line(instance="test-loop-loop"), "left.json": {"home": False}}
    for n in (1, 2):
        behind, front, shown_ = (f"b{n}", f"TB{n}"), (f"f{n}", f"TF{n}"), tree(["T0", f"TB{n}", f"TF{n}"])
        files |= {f"ready-{n}.json": ready_line(n, 500 + n), f"ids-{n}.json": {"behind": behind, "front": front}, f"before-{n}.json": shown_, f"after-{n}.json": shown_,
                  f"server-before-{n}.json": belfry_list(front[0], behind[0]), f"server-after-{n}.json": "[]", f"remote-{n}.json": {"terminals": [], "errors": []},
                  f"events-front-{n}.txt": bridge_of(front[0], *GONE), f"made-{n}.txt": bridge_of(front[0], "created") if n == 1 else "",
                  f"events-behind-{n}.txt": bridge_of(behind[0], *(GONE if n == 1 else ("restore probe: state=gone", "isn't listening: over"))),
                  **{f"starts-{name}-{n}.txt": "77\n" for name in ("behind", "front")}, **{f"closed-{name}-{n}.json": {"tabID": "x"} for name in ("behind", "front")}}
    return files


def running():
    def seen(name, found, **more):
        status, everything = ran_there(found, **more)
        return {f"{name}-run.json": status, f"{name}-all.json": json.dumps(everything)}

    def saved(word):
        return {f"project-{word}.json": {"project": "P"}, f"saved-{word}.json": {"id": "P", "created": True}}
    three, one_pane = terms(SHELLS), (SHELLS,)
    start = {"first.json": opened("A"), "first-list.json": project_list("A", *PLACED), "remote.json": in_batty(three), **seen("server", three)}
    changed = terms(("Server", "Renamed"))
    theirs, other = terms(SHELLS, start=None), {"started": True, "adopted": True, "run": "run-1", "terminals": ["t1", "t2", "t3"]}
    ended_tab = terms(SHELLS, start=None, Tests=7)
    left = [theirs[0], theirs[2]]
    long = [f"Tab {n}" for n in range(1, 13)]
    attached = {"first.json": opened("A", True), "first-list.json": project_list("A", *one_pane), "again.json": opened("B", True), "again-list.json": project_list("B", *one_pane),
                "other.json": other, "closed.json": {"sessionID": "A"}}
    counted = {**{f"starts-{n}.txt": "77\n" for n in (1, 2, 3)}, **{f"stray-{n}.json": {"text": ""} for n in (1, 2, 3)}}
    more = [*theirs, *terms(("Elsewhere",), 4, None)]
    quit_ended = terms(SHELLS, Server=0, Tests=0, Shell=0)
    then = terms(SHELLS, 4, "s2")
    shell_ended = terms(SHELLS, start=None, Shell=7)

    def held(key, observers=1):
        return {"id": "t1", "observerCount": observers, **({"controlledBy": {"type": "device", "deviceName": "studio", "keyHash": key}} if key else {})}

    def in_order(found, active):
        """`list`: every terminal's Tab in one Pane."""
        pane = {"id": "P2", "activeTabID": active, "tabs": [{"id": f"tab-{one['id']}", "title": one["description"]} for one in found]}
        return {"pid": 1, "windows": [{"id": "W1", "selectedSessionID": "A", "sessions": [{"id": "A", "root": {"leaf": {"pane": pane}}}]}]}
    return {
        "project-relaunch-elsewhere": {
            **saved("relaunchelsewhere"), **attached, **counted, **HOLDER_ENDED, "added.json": {"run": "run-1", "terminals": ["t4"]},
            "remote.json": in_batty(theirs, ("t3",)), **seen("server", theirs, connected=2), "after.json": in_order(more, "tab-t1"), "remote-after.json": in_batty(more, ("t3", "t4")),
            **seen("server-after", more, connected=2), "waiting.json": held("mine"), "taken.json": held("other"), "let-go.json": {"seconds": 12.5, "terminal": "t1"}, "left.json": held(None),
            "events.txt": log("RemoteTerminalBridge", "opening as observer"), "remote-left.json": in_batty(more, ("t1", "t3", "t4")), **seen("server-again", more), "starts-4.txt": "80\n", "stray-4.json": {"text": ""}},
        "project-relaunch-closed": {
            **saved("relaunchclosed"), **attached, **counted, "remote.json": in_batty(theirs), **seen("server", theirs), "tab-closed.json": {"tabID": "x"},
            "remote-after.json": in_batty([shell_ended[0], shell_ended[2]]), **seen("server-after", shell_ended), "ended-closed.json": {"tabID": "x"},
            "again-list.json": project_list("B", ("Server", "Tests")), "remote-again.json": in_batty(theirs[:2]), **seen("server-again", theirs[:2])},
        "project-relaunch-ended": {
            **saved("relaunchended"), **start, "over-while-closed.json": {"state": "ended"}, "ended-run.json": ran_there(quit_ended)[0], **seen("server-after", quit_ended),
            "remote-after.json": in_batty(quit_ended), "again.json": opened("B"), "again-list.json": project_list("B", *PLACED), "remote-again.json": in_batty(then),
            "after.json": project_list("A", *PLACED), "old.txt": "A\n",
            "server-again-run.json": ran_there(then, run="run-2")[0], "server-again-all.json": json.dumps([*quit_ended, *then])},
        "project-relaunch-away": {
            **saved("relaunchaway"), **start, "away.json": {"server": "T"}, "away-again.json": {"server": "T"}, "said.json": {"over": False},
            **{f"{stem}.json": in_order(three, "tab-t1") for stem in ("away-list", "away-again-list", "after", "back-list")},
            "remote-after.json": in_batty(three), **seen("server-after", three), "froze.json": {"seconds": 55.2, "terminal": "t1"}, "waiting.json": held("mine"),
            "remote-back.json": in_batty(three), "back.json": held("mine", 0), **seen("server-again", three)},
        "project-open": {
            **saved("open"), "known.json": opened("K"), "known-closed.json": {"sessionID": "K"}, **seen("known", terms(SHELLS, 7)), "saved-private.json": {"id": "J9", "created": True},
            "ids.json": {"terminal": "r1", "tab": "T1", "project": "Remote Loop open 1", "folder": "/private/x/open", "private": "Remote Loop private 1", "path": "/Users/me/Public", "app": "co.sstools.Batty.beta"},
            "listed.json": ran({"projects": [{"id": "P", "name": "Remote Loop open 1", "folder": "/x/open", "isOpen": False, "opens": True}], "server": "test-loop-loop"}),
            "first.json": inside_opened(True), "second.json": inside_opened(False), "private.json": no("invalid", 4, field="name"), "invented.json": no("invalid", 4, field="name"),
            "before.json": tree(["T0"]), "during.json": behind_front(), "after.json": behind_front(), "shown.json": {"sessionID": "A"}, "shown-list.json": behind_front(),
            "front-before.txt": '"CFBundleIdentifier"="com.apple.finder"\n', "front-after.txt": '"CFBundleIdentifier"="com.apple.finder"\n',
            **seen("server", three), **seen("server-again", three), "server-requests.json": on_belfry(*[DONE] * 5),
            "bells-before.json": {"entries": []}, "bells.json": {"entries": []}, "closed.json": {"sessionID": "A"}, "close.json": {"tabID": "T1"}, "terminated.json": {"closedTabID": None}},
        "project-start": {**saved("start"), "project-start.json": {"project": "P", "folder": "/private/x/start"}, **start,
                          "here.json": opened("H"), "here-list.json": project_list("H", *PLACED), "here-remote.json": in_batty([]), "here-all.json": "[]", "here-closed.json": {"sessionID": "H"},
                          "listed.json": {"projects": [{"id": "P", "rootPath": "/x/start"}, {"id": "Q", "rootPath": "/x/other"}]},
                          "again.json": opened("A", created=False), "closed.json": {"sessionID": "A"}, **seen("server-again", three), **seen("server-closed", three)},
        "project-again": {**saved("again"), **start, "renamed.json": {"tabID": "x"}, "terminated.json": {"closedTabID": "x"}, "closed.json": {"sessionID": "A"},
                          "again.json": opened("B", True), "again-list.json": project_list("B", ("Server", "Renamed")), "remote-again.json": in_batty(changed), **seen("server-again", changed)},
        "project-relaunch": {**saved("relaunch"), **start, "remote-after.json": in_batty(three), "closed.json": {"sessionID": "A"}, "again.json": opened("B", True),
                             "again-list.json": project_list("B", *PLACED), "remote-again.json": in_batty(three), **seen("server-again", three)},
        "project-ended": {**saved("ended"), **start, **{f"terminated-{name}.json": {"closedTabID": "x"} for name in SHELLS}, "ended-run.json": ran_there([])[0],
                          "again.json": opened("B"), "again-list.json": project_list("B", *PLACED), "remote-again.json": in_batty(terms(SHELLS, 4, "s2")), **seen("server-again", terms(SHELLS, 4, "s2"), run="run-2")},
        "project-frozen": {**saved("frozen"), **start, "frozen.json": "", "frozen.rc": "4\n", "frozen.err": "batty: Can't reach test-loop-loop. Nothing was opened or started.\n",
                           "before.json": tree(["T0"]), "after.json": tree(["T0"]), "server-frozen-all.json": "[]", "server-frozen-run.json": "", "server-frozen-run.rc": "2\n"},
        "project-dropped": {name: content for what in ("answer", "request") for name, content in {
            **saved(what), f"{what}-lost.txt": f"{what} 9000\n", f"{what}.json": opened(what), f"{what}-list.json": project_list(what, long),
            f"{what}-remote.json": in_batty(terms(long)), **seen(f"{what}-server", terms(long))}.items()},
        "project-twice": {**saved("twice"), "one.json": opened("A", created=False), "two.json": opened("A", True), "other.json": {**other, "adopted": False},
                          "remote.json": in_batty(theirs), **seen("server", theirs)},
        "project-elsewhere": {**saved("elsewhere"), **attached, **counted, **HOLDER_ENDED, "remote.json": in_batty(theirs, ("t1",)), "remote-again.json": in_batty(theirs, ("t1",)),
                              **seen("server", theirs, connected=2), **seen("server-again", theirs, connected=2)},
        "project-ended-tab": {**saved("endedtab"), **attached, **counted, "remote-again.json": in_batty(ended_tab), **seen("server-again", ended_tab), "tab-closed.json": {"tabID": "x"},
                              "third.json": opened("C", True), "third-list.json": project_list("C", ("Server", "Shell")), "remote-third.json": in_batty(left), **seen("server-third", left)},
        "project-detach": {**saved("detach"), **attached, **counted, "remote.json": in_batty(theirs), **seen("server", theirs, connected=1), "detached.json": {"sessionID": "A"},
                           "detached-run.json": ran_there(theirs)[0], **seen("server-detached", theirs),
                           "remote-detached.json": {"terminals": [{**row, "openTabID": None, "controlledHere": False} for row in in_batty(theirs)["terminals"]], "errors": []},
                           "remote-again.json": in_batty(theirs), **seen("server-again", theirs, connected=1)},
        "project-arranged": arranged_alone(saved, seen),
        "project-arranged-both": arranged_by_both(saved, seen),
        "project-arranged-away": arranged_away(saved, seen),
        "project-added": added_elsewhere(saved, seen),
        "project-reconnect-held": {**saved("held"), **start, "closed.json": {"sessionID": "A"}, **HOLDER_ENDED, "held.json": {**held("mine"), "id": "t2"},
                                   "attach-held.json": reply("t2", "tab-t2", "observer"), "attach-free.json": reply("t1", "tab-t1", "controller"), "remote-reconnected.json": in_batty(three),
                                   "events.txt": log("RemoteTerminalBridge", "opening as observer"), **seen("server-after", three)},
        "project-end": {**saved("end"), "other.json": {**other, "adopted": False}, "first.json": opened("A", True), "first-list.json": project_list("A", *PLACED),
                        "remote.json": in_batty(theirs, ("t1",)), **seen("server", theirs, connected=2), "holder-refused.txt": "controls\n", "holder.txt": "controls\nended\n",
                        "refused.json": ending("running", remaining=[("t1", "Controlled from studio"), ("t2", None), ("t3", None)]), "refused.rc": "4\n", **seen("server-refused", theirs, connected=2),
                        "ended.json": ending("ended", ended=("t1", "t2", "t3")), "sent.txt": SENT, "server-ended-run.json": ran_there(quit_ended)[0], "server-ended-all.json": "[]",
                        "remote-ended.json": in_batty([]), "ended-list.json": tree(["T0"]), "again.json": opened("B"), "again-list.json": project_list("B", *PLACED),
                        "remote-again.json": in_batty(then), **seen("server-again", then, run="run-2")},
        "project-end-frozen": {**saved("endfrozen"), **start, "frozen.json": {"error": {"kind": "unreachable", "message": "Can't reach test-loop-loop. Nothing was ended."}}, "frozen.rc": "4\n",
                               "frozen-sent.txt": "", **seen("server-frozen", three), "midway.json": ending("ended", ended=("t1", "t2", "t3")), "midway-sent.txt": SENT,
                               "server-midway-run.json": ran_there(quit_ended)[0], "server-midway-all.json": "[]"},
        "project-server-restart": project_restarted(saved, seen, other),
        "project-commands": {**saved("commands"), **attached, "other.json": {**other, "adopted": False}, **{f"starts-{n}.txt": "ran\n" for n in (1, 2, 3)}, "typed.json": {"typedAgain": False},
                             "remote-again.json": in_batty(theirs), **seen("server-again", theirs)},
    }


def split(direction, *children):
    return {direction: list(children)}


def arrangement(shape, writes, saved=("0.0", "0.1", "1.0"), names=()):
    """What the server has of a run's Panes. A Tab is its terminal's id here, and its place `slot-<id>`."""
    def node(shape_):
        if isinstance(shape_, str):
            return {"view": {"kind": shape_}}
        if isinstance(shape_, list):
            return {"pane": [f"slot-{one}" for one in shape_]}
        [(direction, children)] = shape_.items()
        return {"split": direction, "children": [node(one) for one in children]}
    origins = {f"slot-t{n}": place for n, place in enumerate(saved, 1)}
    return {"arrangement": json.dumps({"v": 1, "root": node(shape), "titles": {f"slot-{one}": name for one, name in names}, "saved": origins}), "arrangementRevision": writes + 1}


def session_of(session, shape, names, tab="tab-{}"):
    """`list` with this Session, whose Splits have two sides each."""
    def node(shape_):
        if isinstance(shape_, str):
            return {"leaf": {"pane": {"id": f"{session}-{shape_}", "kind": shape_, "tabs": []}}}
        if isinstance(shape_, list):
            return {"leaf": {"pane": {"id": f"{session}-{shape_[0]}", "kind": "terminal", "tabs": [{"id": tab.format(one), "title": dict(names)[one]} for one in shape_]}}}
        [(direction, [first, *rest])] = shape_.items()
        return halves(node(first), node(rest[0] if len(rest) == 1 else {direction: rest}), direction)
    window = tree(["T0"])["windows"][0]
    return {"pid": 1, "windows": [{**window, "selectedSessionID": session, "sessions": [*window["sessions"], {"id": session, "root": node(shape)}]}]}


NAMED = (("t1", "Server"), ("t2", "Tests"), ("t3", "Shell"))
RENAMED = (*NAMED[:2], ("t3", "Renamed"))
WITH_NEW = (*NAMED, ("t4", "Elsewhere"))
START = split("horizontal", ["t1", "t2"], ["t3"])
GIT = split("horizontal", split("vertical", ["t1", "t2"], "git-status"), ["t3"])
VIEWS = split("horizontal", split("vertical", ["t1", "t2"], "git-status"), split("vertical", ["t3"], "system-metrics"))
METRICS = split("horizontal", ["t1", "t2"], split("vertical", ["t3"], "system-metrics"))
BOTH = split("horizontal", split("vertical", ["t1", "t2", "t4"], "git-status"), split("vertical", ["t3"], "system-metrics"))


def arranged_run(found, *what, names=RENAMED, **more):
    return {**ran_there(found)[0], **arrangement(*what, names=names, **more)}


def arranged_alone(saved, seen):
    first, now = terms(SHELLS), terms(("Server", "Tests", "Renamed"))
    return {**saved("arranged"), "first.json": opened("A"), "remote.json": in_batty(first), **seen("server", first), "server-run.json": arranged_run(first, START, 0, names=NAMED),
            **{f"{stem}.json": {"tabID": "x"} for stem in ("renamed", "tab-closed")}, **{f"{stem}.json": {"paneID": "x"} for stem in ("view-git-status", "view-system-metrics", "view-closed")},
            "with-git-status-run.json": arranged_run(now, GIT, 1), "with-system-metrics-run.json": arranged_run(now, VIEWS, 2), "before.json": session_of("A", VIEWS, RENAMED),
            "again.json": opened("B", True), "again-list.json": session_of("B", VIEWS, RENAMED), "remote-again.json": in_batty(now),
            **seen("server-again", now), "server-again-run.json": arranged_run(now, VIEWS, 2), "without-git-status-run.json": arranged_run(now, METRICS, 3),
            "third.json": opened("C", True), "third-list.json": session_of("C", METRICS, RENAMED), "remote-third.json": in_batty(now),
            **seen("server-third", now), "server-third-run.json": arranged_run(now, METRICS, 3)}


def arranged_by_both(saved, seen):
    first = terms(SHELLS)
    more = [*first, *terms(("Elsewhere",), 4, None)]
    return {**saved("arrangedboth"), "first.json": opened("A"), "remote.json": in_batty(first), **seen("server", first),
            **{f"{stem}.json": {"paneID": "x"} for stem in ("view-git-status", "view-system-metrics")}, "with-git-status-run.json": arranged_run(first, GIT, 1, names=NAMED),
            "added.json": {"run": "run-1", "terminals": ["t4"]}, "added-run.json": ran_there(more)[0],
            "again.json": opened("B", True), "with-system-metrics-run.json": arranged_run(more, BOTH, 2, names=WITH_NEW), "before.json": session_of("B", BOTH, WITH_NEW), "remote-again.json": in_batty(more),
            "third.json": opened("C", True), "third-list.json": session_of("C", BOTH, WITH_NEW), "remote-third.json": in_batty(more),
            **seen("server-third", more), "server-third-run.json": arranged_run(more, BOTH, 2, names=WITH_NEW), "starts-4.txt": "80\n", "stray-4.json": {"text": ""}}


def in_front(tree_, focused="t3"):
    """`list` as it says which Pane and Tab are in front; in a Session of the Project the Pane with `focused`."""
    tree_ = json.loads(json.dumps(tree_))
    for one in tree_["windows"][0]["sessions"]:
        for pane in rlc.panes({"windows": one["root"]}):
            tabs = [tab["id"] for tab in pane["tabs"]]
            pane.update(activeTabID=tabs[0] if tabs else f"none-{pane['id']}", isFocused=f"tab-{focused}" in tabs or tabs == ["T0"])
    return tree_


ADDED = split("horizontal", ["t1", "t2", "t4"], ["t3"])


def arranged_away(saved, seen):
    found = terms(SHELLS)
    began, now = arranged_run(found, START, 0, names=NAMED), arranged_run(found, METRICS, 1, names=NAMED)
    return {**saved("arrangedaway"), "first.json": opened("A"), "remote.json": in_batty(found), **seen("server", found), "server-run.json": began,
            "away.json": UNREACHABLE, "view-system-metrics.json": {"paneID": "x"}, "with-system-metrics-run.json": began, "before.json": session_of("A", METRICS, NAMED),
            "away-again.json": UNREACHABLE, "relaunched.json": {"sessionID": "A2"}, "relaunched-list.json": session_of("A2", METRICS, NAMED), **seen("server-away", found), "server-away-run.json": began,
            "remote-after.json": in_batty(found), "after.json": session_of("A2", METRICS, NAMED), **seen("server-after", found), "server-after-run.json": now,
            "again.json": opened("B", True), "again-list.json": session_of("B", METRICS, NAMED), "remote-again.json": in_batty(found), **seen("server-again", found), "server-again-run.json": now}


def added_elsewhere(saved, seen):
    first = terms(SHELLS)
    more = [*first, *terms(("Elsewhere",), 4, None)]
    return {**saved("added"), "first.json": opened("A"), "remote.json": in_batty(first), **seen("server", first), "server-run.json": arranged_run(first, START, 0, names=NAMED),
            "focus.rc": "0\n", "before.json": in_front(session_of("A", START, NAMED)), "added.json": {"run": "run-1", "terminals": ["t4"]}, "added-run.json": ran_there(more)[0],
            "after.json": in_front(session_of("A", ADDED, WITH_NEW)), "remote-added.json": in_batty(more, ("t4",)), **seen("server-added", more), "server-added-run.json": arranged_run(more, START, 0, names=NAMED),
            "again.json": opened("B", True), "again-list.json": session_of("B", ADDED, WITH_NEW), "remote-again.json": in_batty(more), **seen("server-again", more), "server-again-run.json": arranged_run(more, START, 0, names=NAMED),
            "starts-4.txt": "80\n", "stray-4.json": {"text": ""}}


def lost_line(project, session, how="started again false, lost true"):
    return f"2026-12-26 09:00:00.000 Df Batty Beta[1:2] [co.sstools.Batty.beta:AppStateStore+RunRestore] project {project} of session {session} isn't running any more; {how}\n"


def project_restarted(saved, seen, other):
    """K is the other device's Project, with commands, and P Batty Beta's own, without."""
    def of_k(found):
        return json.loads(json.dumps(found).replace('"P"', '"K"').replace('"t', '"k'))

    def lost(found, run):
        return {**ran_there(found, run=run)[0], "state": "lost", "slots": [{**slot, "state": "lost"} for slot in ran_there(found)[0]["slots"]]}

    theirs, ours, then = of_k(terms(SHELLS, start=None)), terms(SHELLS), terms(SHELLS, 4, "s2")
    k, p = project_list("K", SHELLS), project_list("P1", *PLACED)
    both, came_back = ({**k, "windows": [{**k["windows"][0], "sessions": [*k["windows"][0]["sessions"], one["windows"][0]["sessions"][-1]]}]}
                       for one in (p, json.loads(json.dumps(p).replace("P1-", "new-"))))
    return {**saved("back"), "project-kept.json": {"project": "K"}, "saved-kept.json": {"id": "K", "created": True}, "other.json": {**other, "adopted": False},
            "ready-before.json": ready_line(), "ready-0.json": ready_line(), "ready.json": ready_line(instance="test-loop-loop"), "ready-1.json": ready_line(1, 501), "left.json": {"home": False},
            "kept.json": opened("K", True), "kept-list.json": k, "kept-remote.json": in_batty(theirs), **seen("kept-server", theirs, run="run-k"),
            "back.json": opened("P1"), "back-list.json": both, "back-remote.json": in_batty(ours), **seen("back-server", ours),
            "before.json": both, "after.json": both, "over.txt": lost_line("k", "K") + lost_line("p", "P1"),
            **{name: content for stem in ("kept-server-after", "kept-server-third") for name, content in {f"{stem}-run.json": lost(theirs, "run-k"), f"{stem}-all.json": "[]"}.items()},
            "back-server-after-run.json": lost(ours, "run-1"), "back-server-after-all.json": "[]",
            "back-again.json": opened("P1", created=False), "back-again-list.json": came_back, "back-remote-again.json": in_batty(then), **seen("back-server-again", then, run="run-2"),
            "back-third.json": opened("P1", created=False), **seen("back-server-third", then, run="run-2"),
            **{f"starts-{n}.txt": "ran\n" for n in (1, 2, 3)}, "typed.json": {"typedAgain": False}, "kept-closed.json": {"sessionID": "K"}, "back-closed.json": {"sessionID": "P1"}}


def good():
    ended = {"ended": {"state": "exited"}}
    files = {
        "launch/app.json": {"pid": "100"},
        "servers/servers.json": {"servers": [{"name": "UITest Server", "pin": "2" * 64, "hosts": ["uitest.invalid"], "createDenied": False}]},
        "list/list.json": listing(),
        "list/ended.json": listing(**ended),
        "list/disconnected.json": {"terminals": [t for t in listing()["terminals"] if t.get("disconnected")], "errors": []},
        "refused/before.json": tree(["T0"]),
        "refused/attach.json": refusal("agent-control-off"),
        "refused/attach.rc": "4\n",
        "refused/after.json": tree(["T0"]),
        "refused/remote.json": listing(),
        "attach/attach.json": reply(D, "T1", "controller"),
        "attach/remote.json": listing(disconnected={**HELD, "openTabID": "T1"}),
        "attach/after.json": tree(["T0", "T1"]),
        "observe/attach.json": reply(E, "T2", "observer"),
        "observe/remote.json": listing(controlled_elsewhere={"openTabID": "T2"}),
        "observe/after.json": tree(["T0", "T1", "T2"]),
        "detach/open.json": listing(disconnected={**HELD, "openTabID": "T1"}),
        "detach/close.json": {"tabID": "T1"},
        "detach/closed.json": listing(),
        "detach/closed-tabs.json": tree(["T0", "T2"]),
        "detach/last.json": reply(D, "T3", "controller"),
        "detach/remote.json": listing(disconnected={**HELD, "openTabID": "T3"}),
        "detach/after.json": tree(["T0", "T2", "T3"]),
        "collect/meta.json": {"done": True},
        "collect/crashes.txt": "",
    }
    for stem in ("servers", "list", "attach"):
        files[f"off/{stem}.json"] = refusal("feature-off")
        files[f"off/{stem}.err"] = "batty: Remote Terminals is off\n"
    for file in [f for f in files if f.endswith(".json") and f.split("/")[0] not in ("launch", "collect")]:
        files.setdefault(file.removesuffix(".json") + ".rc", "4\n" if file.startswith("off/") else "0\n")
    for name in STAND_IN.split(","):
        files[f"{name}/meta.json"] = {"pidBefore": "100", "pidAfter": "200" if name == "off" else "100", "seconds": 3, "done": True}
    return {**files, **real()}


def run(files, *args, scenarios=ALL):
    """One folder for all cases: only what differs from the case before is written."""
    root = Path(results.name)
    wanted = {name: content if isinstance(content, str) else json.dumps(content) for name, content in files.items()}
    for name in on_disk_now.keys() - wanted.keys():
        (root / name).unlink()
        if not any((root / name).parent.iterdir()):
            (root / name).parent.rmdir()
        del on_disk_now[name]
    for name, text in wanted.items():
        if on_disk_now.get(name) != text:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            on_disk_now[name] = text
    (root / "result.json").unlink(missing_ok=True)
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        code = rlc.main(["--results", str(root), "--out", str(root / "result.json"), "--scenarios", scenarios, *args])
    return code, out.getvalue().splitlines()[-1], json.loads((root / "result.json").read_text())


def expect(label, files, code, line, *args, **kw):
    global cases
    cases += 1
    got_code, got_line, result = run(files, *args, **kw)
    status = {0: "passed", 1: "failed", 2: "error"}[code]
    if got_code != code or line not in got_line or result["status"] != status:
        sys.exit(f"FAIL {label}: wanted {code} with {line!r}, got {got_code}: {got_line}")
    return result


def change(name, content):
    files = good()
    if content is None:
        del files[name]
    else:
        files[name] = content
    return files


# RESTARTS names the scenarios whose steps restart the app, and no others. The stand-in's aren't in that file.
cases += 3
assert sorted(FOUND) == sorted(rlc.REAL), f"scenarios read from remote-loop-scenarios.zsh, but not in REAL, or the other way round: {sorted(set(FOUND) ^ set(rlc.REAL))}"
listed = rlc.RESTARTS - set(STAND_IN.split(",")) - set(rlc.PROMPTS)
assert RESTARTING == listed, f"restart the app, but not in RESTARTS: {sorted(RESTARTING - listed)}; in RESTARTS, but don't: {sorted(listed - RESTARTING)}"
assert app_restarts(SCRIPT.replace("\n  drop)\n", "\n  drop)\n    second_device drop\n"))["drop"] and not FOUND["drop"]

# What the holder said is kept before anything ends its stream.
cases += 1
assert SCRIPT.count("holder-kept.txt") == 1 and len(re.findall(r'\n *keep_holder\n *kill -TERM "\$\w+"; trap - EXIT\n *project_over\b', SCRIPT)) == 3

result = expect("a good run", good(), 0, "CHECK REMOTE: PASSED (68 scenarios; 2 not run)")
assert [s["name"] for s in result["scenarios"]] == ALL.split(",") and all(s["checks"] for s in result["scenarios"])
assert "knownFailures" not in result
rlc.KNOWN["half-open/answered"] = "#1"
result = expect("a known failure", change("half-open/noticed.json", {"noticed": True, "answered": False}), 0, "CHECK REMOTE: PASSED (68 scenarios; 1 known failure, 2 not run)")
assert result["knownFailures"] == [{"check": "half-open/answered", "issue": "#1"}]
expect("a known failure that is gone", good(), 1, "half-open/answered: expected \"a failure (#1)")
rlc.KNOWN.clear()
assert result["schema"] == 1 and {"name": "never", "why": "needs a click: #1251 part E, in the VM"} in result["notRun"]
result = expect("one scenario", good(), 0, "PASSED (1 scenario; 69 not run)", scenarios="detach")
assert {"name": "attach", "why": "not asked for"} in result["notRun"]

# Broken expectations are FAILED.
expect("wrong role", change("attach/attach.json", reply(D, "T1", "observer")), 1, 'FAILED (attach/role: expected "controller", got "observer"')
expect("missing Tab", change("attach/after.json", tree(["T0"])), 1, 'attach/pane: expected "P1", got "no Pane"')
untitled = json.loads(json.dumps(tree(["T0", "T1"])).replace("uitest-remote-ready", "Tab"))
expect("a Tab that shows nothing", change("attach/after.json", untitled), 1, 'attach/shown-title: expected "uitest-remote-ready", got "Tab"')
extra = good()["servers/servers.json"]
extra["servers"].append({"name": "Studio", "pin": "a" * 64})
expect("an extra server", change("servers/servers.json", extra), 1, "servers/count: expected 1, got 2")
expect("another pin", change("servers/servers.json", {"servers": [{"name": "UITest Server", "pin": "a" * 64}]}), 1, "servers/pin")
expect("a refusal instead of a reply", change("servers/servers.json", refusal("no-servers")), 1, 'servers/servers-answered: expected "reply", got "error no-servers"')
expect("an answer from a call that failed", change("attach/attach.rc", "139\n"), 1, 'attach/attach-exit-code: expected "0", got "139"')
expect("a refusal that exits 0", change("off/list.rc", "0\n"), 1, "off/list-fails")
expect("no exit code", change("servers/servers.rc", None), 2, "servers/servers.rc is missing")
expect("an ended terminal that vanished", change("list/ended.json", {"terminals": [], "errors": []}), 1, 'list/ended: expected "exited", got null')
expect("no attention", change("list/list.json", listing(needs_you={"attention": "none"})), 1, "list/attention")
expect("disconnected missing", change("list/disconnected.json", {"terminals": [], "errors": []}), 1, "list/disconnected")
expect("allowed without the setting", change("refused/attach.json", reply(D, "T1", "controller")), 1, "refused/kind")
expect("a refusal that opened a Tab", change("refused/after.json", tree(["T0", "T1"])), 1, "refused/nothing-changed")
expect("a refusal that selected a Tab", {**good(), "refused/before.json": tree(["T0", "T1"], "T0"), "refused/after.json": tree(["T0", "T1"], "T1")}, 1, "refused/nothing-changed")
expect("another Tab in the list", change("attach/remote.json", listing(disconnected={**HELD, "openTabID": "T9"})), 1, "attach/open-tab")
expect("an observer in control", change("observe/remote.json", listing(controlled_elsewhere={"openTabID": "T2", "controlledHere": True})), 1, "observe/controlled-here: expected false, got true")
expect("a closed Tab still there", change("detach/closed-tabs.json", tree(["T0", "T1"])), 1, "detach/closed-tab")
expect("--last took another one", change("detach/last.json", reply("uitest-needs-you", "T3", "controller")), 1, "detach/terminal")
expect("on when off", change("off/servers.json", good()["servers/servers.json"]), 1, "off/servers-kind")
expect("off names a server", change("off/attach.err", "batty: UITest Server is off"), 1, "off/names-no-server")
expect("the app restarted", change("observe/meta.json", {"pidBefore": "100", "pidAfter": "150", "seconds": 1, "done": True}), 1, "observe/same-app")
expect("the app is gone", {**good(), "attach/meta.json": {"pidBefore": "100", "pidAfter": "", "seconds": 1, "done": True}, "attach/attach.json": ""}, 1, "attach/same-app")
expect("a crash report", change("collect/crashes.txt", "Batty Beta-1.ips\n"), 1, "collect/no-crash-report")

# The scenarios with a real server.
expect("only them", {k: v for k, v in good().items() if not k.startswith("launch/")}, 0, "PASSED (61 scenarios; 9 not run)", scenarios=REAL)
expect("a first Tab that takes no requests", change("create/events.txt", log("GatewayStreamRelay", "opening as controller at 127.0.0.1")), 1, "create/takes-requests: expected true, got false")
expect("a freeze that nobody notices", change("half-open/noticed.json", {"noticed": False, "answered": False}), 1, "half-open/noticed: expected true, got false")
expect("a frozen server's stream given up", change("half-open/events.txt", PATH_LOST), 1, "half-open/same-stream: expected [0, 0], got [1, 1]")
expect("a second terminal after a freeze", change("half-open/server-after.json", belfry_list("r1", "r2")), 1, "half-open/on-server")
expect("a dead connection that nobody mentions", change("half-open-path/events.txt", PATH_LOST.replace("server silent", "x")), 1, "half-open-path/noticed: expected true, got false")
expect("a dead connection that comes back twice", change("half-open-path/events.txt", PATH_LOST * 2), 1, "half-open-path/dropped: expected 1, got 2")
expect("a late Tab that draws on the main screen", change("modes-late/left.json", {"lines": ["loop-4", "editor-2"]}), 1, 'modes-late/left: expected ["loop-4"], got ["loop-4", "editor-2"]')
expect("the main screen in a late Tab", change("modes-late/during.json", {"lines": ["loop-3", "editor-1", "editor-2"]}), 1, "modes-late/during")
expect("a controller that the app wasn't told of", change("control-named/events.txt", log("RemoteTerminalBridge", "live as observer (rebuild)")), 1, "control-named/told")
expect("a controller that let go unheard", change("control-named/events.txt", log("RemoteTerminalBridge", "the server says who has control: held")), 1, "control-named/told")
expect("modes that the app wasn't told", change("modes-late/events.txt", log("RemoteTerminalBridge", "live as observer (rebuild)")), 1, "modes-late/told: expected 1, got 0")
expect("a line lost with a dead connection", change("half-open-path/screen.json", drawn(12)["screen.json"]), 1, "half-open-path/screen")
expect("a Tab that was drawn again", change("drop/events.txt", log("RemoteTerminalBridge", "live as controller (rebuild)")), 1, "drop/second-join")
expect("another shell", change("create/info.json", {"terminal": "r9", "folder": "/x/terminals/first/work"}), 1, "create/same-id-in-shell")
expect("not on the server", change("create/on-server.json", belfry_list()), 1, "create/on-server")
doubled = {**drawn(7)["screen.json"], "lines": ["loop-1", "loop-2"] + drawn(7)["screen.json"]["lines"]}
expect("doubled output", change("drop/screen.json", doubled), 1, "drop/screen")
expect("lost output", change("drop/screen.json", drawn(6)["screen.json"]), 1, "drop/screen")
expect("doubled output after a relaunch", change("relaunch/cursor.json", {"row": 5}), 1, "relaunch/cursor-row: expected 3, got 5")
expect("a line that the Tab lost at a relaunch", change("relaunch/screen.json", {"tabID": "T1", "lines": ["loop-2"]}), 1, "relaunch/screen")
expect("a Tab nobody can read after a relaunch", change("relaunch/screen.json", {"error": "tab T1 isn't known"}), 1, "relaunch/screen-answered")
expect("nobody answers", change("relaunch/cursor.json", {"row": None}), 1, "relaunch/cursor-row: expected 3, got null")
expect("an old question answered again", change("relaunch/stray.json", {"text": "\x1b[3;1R"}), 1, "relaunch/sent-nothing-unasked")
expect("a Tab that came back twice", change("relaunch/after.json", tree(["T0", "T1", "T1"])), 1, "relaunch/tabs")
expect("a helper that ended with the app", change("relaunch-quick/helper-again.txt", HELPER_AGAIN.replace("pid=41", "pid=42")), 1, 'relaunch-quick/same-helper: expected ["41"], got ["42"]')
expect("a helper that launchd held back", change("relaunch-quick/helper-again.txt", HELPER_LOST), 1, "relaunch-quick/attempts: expected 1, got 2")
expect("an attempt that failed", change("relaunch-quick/helper-again.txt", HELPER_AGAIN + helper("GatewayClient] Remote Terminals helper attempt 1 failed; retrying in 1.0 s")), 1, "relaunch-quick/no-failed-attempt")
expect("a helper that nobody reached again", change("relaunch-quick/helper-again.txt", helper(CONNECTING)), 1, "relaunch-quick/same-helper")
expect("a second terminal", change("drop/server-after.json", belfry_list("r1", "r2")), 1, "drop/on-server")
expect("two Tabs with terminals", change("drop/remote.json", {"terminals": mine()["terminals"] + mine("T2", "r2")["terminals"], "errors": []}), 1, "drop/terminals-in-tabs")
expect("no control", change("drop/remote.json", mine(controlledHere=False)), 1, "drop/controlled-here")
expect("a dead shell", change("relaunch/shell.json", {"alive": False}), 1, "relaunch/shell-alive")
expect("a refusal that exits 0 here too", change("child/controller.rc", "0\n"), 1, "child/controller-fails")
expect("Belfry's list failed", change("create/on-server.rc", "1\n"), 1, "create/on-server-exit-code")
expect("a child taken over", change("child/controller.json", reply("r2", "T2", "controller")), 1, "child/controller-kind")
expect("a child without its parent", change("child/on-server.json", {"id": "r2"}), 1, 'child/parent: expected "r1", got null')
expect("another exit code", change("ended/remote.json", mine(state="exited", exitCode=0)), 1, "ended/exit-code: expected 7, got 0")
expect("a new terminal for an ended one", change("ended/server-after.json", belfry_list("r1", "r2")), 1, "ended/no-new-terminal")
expect("a Tab that something else woke", change("server-back/events.txt", log("RemoteTerminalBridge", "live as controller (rebuild)")), 1, "server-back/woken-by-answer")
expect("a Tab that came back as observer", change("server-back/events.txt", log("RemoteTerminalBridge", "the server answered; trying once") + log("RemoteTerminalBridge", "live as observer (rebuild)")), 1, "server-back/live-once")
expect("a second terminal when the server was back", change("server-back/server-after.json", belfry_list("r1", "r2")), 1, "server-back/on-server")
expect("a line lost while the server was away", change("server-back/screen.json", good()["drop/screen.json"]), 1, "server-back/")
expect("a closed Tab when the server went", change("server-gone/after.json", tree(["T0"])), 1, "server-gone/tabs")
expect("a server that left its home", change("server-gone/left.json", {"home": True, "shell": False}), 1, "server-gone/server-left")
expect("a create without permission", change("view-only/on-server.json", belfry_list("r2", "r3")), 1, "view-only/nothing-made")
# Requests from the program in the terminal.
result = expect("the short run", good(), 0, "CHECK REMOTE-BETA: PASSED (1 scenario; 69 not run)", "--level", "beta", scenarios="create")
slow = {entry["name"] for entry in result["notRun"] if entry["why"] == "not asked for: takes two minutes, --full runs it"}
runner = (HERE / "run-remote-loop-beta.sh").read_text()
assert slow == set(re.search(r"^SLOW=\((.*)\)$", runner, re.M).group(1).split()), slow
front = {entry["name"] for entry in result["notRun"] if entry["why"] == "only in the VM: saves Projects in Batty Beta and brings it to the front"}
assert front == set(re.search(r"^FRONT=\((.*)\)$", runner, re.M).group(1).split()) == set(RUNNING.split(",")) - {"project-commands", "server-restart", "project-server-restart"}, front
for typing in ("project-commands", "project-server-restart"):
    assert {"name": typing, "why": "only in the VM: types into a login shell"} in result["notRun"]
assert {"name": "server-restart", "why": "not asked for: restarts the test server, only by name"} in result["notRun"]
assert "BY_NAME=(server-restart)\n" in runner and "project-server-restart" not in runner


def leaks(stem, text):
    answer = json.loads(good()[f"requests/{stem}.json"]["stdout"])
    return change(f"requests/{stem}.json", ran({**answer, "extra": text}, good()[f"requests/{stem}.json"]["exit"]))


NOTHING = "requests/tells-nothing-of-others"
expect("another Session's Tab", leaks("list", "local-tab"), 1, f'{NOTHING}: expected [], got ["local-tab"]')
expect("another Session's name", leaks("info", "Session 2"), 1, NOTHING)
expect("a folder of this Mac", leaks("id", "/x/loop-elsewhere-1"), 1, NOTHING)
both = leaks("other", "/x/loop-elsewhere-1")
expect("a folder in a refusal", {**both, "requests/nowhere.json": both["requests/other.json"]}, 1, NOTHING)
expect("a picture of the user's", leaks("backgrounds", "Pink umbrella"), 1, NOTHING)
slashes = good()["requests/list.json"]
expect("a folder with escaped slashes", change("requests/list.json", {**slashes, "stderr": "\\/x\\/loop-elsewhere-1"}), 1, NOTHING)
below = json.loads(json.dumps(elsewhere()))
below["windows"][0]["sessions"][0].update(path="/Users/admin", name="Session")
below["windows"][0]["sessions"].append({"id": "S8", "name": "Batty", "path": "/Users/admin/Batty", "root": {"leaf": {"pane": {"id": "P8", "tabs": [
    {"id": "T8", "title": "title", "workingDirectory": "/Users/admin"}]}}}})
kept = json.loads(json.dumps(below))
del kept["windows"][0]["sessions"][1]


def beside(folder, **more):
    """The user has another Session, and the terminal's folder lies below theirs."""
    return {**good(), "requests/here.json": below, "requests/after.json": kept, "requests/ids.json": {**good()["requests/ids.json"], "work": "/Users/admin/first/work"},
            "requests/list.json": told(tabs=[{"id": "T1", "title": "Tab", "workingDirectory": folder}], **more)}


expect("the user's own words and folders", beside("/Users/admin/first/work"), 0, "PASSED (68 scenarios; ")
expect("the asking Session's folder", beside("/Users/admin"), 1, f'{NOTHING}: expected [], got ["/Users/admin"]')
expect("the user's other Session", beside("/Users/admin/first/work", other="S8 T8 /Users/admin/Batty"), 1, NOTHING)
expect("a second Session left without a Tab", change("requests/after.json", {"windows": [{**tree(["T0", "T1"])["windows"][0], "sessions": [
    *tree(["T0", "T1"])["windows"][0]["sessions"], {"id": "local-session", "path": "/x/loop-elsewhere-1", "root": {}}]}]}), 1, "requests/sessions-after")
expect("a local Tab listed", change("requests/list.json", told(tabs=[{"id": "T0"}, {"id": "T1"}])), 1, "requests/list-tabs")
expect("other Tabs not counted", change("requests/info.json", told(otherTabs=0)), 1, "requests/info-other-tabs: expected 1, got 0")
expect("the Tab in front answered", change("requests/id.json", ran({"sessionID": "local-session", "paneID": "local-pane", "tabID": "local-tab", "server": "test-loop-loop", "answeredBy": MAC})),
       1, "requests/id: ")
expect("a list that says nothing of the others", change("requests/list.json", told(note=None)), 1, "requests/list-says-only-this-session")
expect("a Pane for belfry attach", change("requests/belfry-attach.json", {"exit": 0, "stdout": "P9\n", "stderr": ""}), 1, "requests/belfry-attach")
server_batty = {"state": "appUnavailable", "exitCode": 3, "message": "batty: app unavailable"}
expect("a status of the server's Batty", change("requests/status.json", ran(server_batty, 3)), 1, "requests/status-exit-code: expected 0, got 3")
expect("a status with the server's own", change("requests/status.json", ran({**HERE_STATUS, "status": {"pid": 1}})), 1, "requests/status: ")
expect("a status of another Mac", change("requests/status.json", ran({**HERE_STATUS, "client": {**HERE_STATUS["client"], "mac": "laptop"}})), 1, "requests/status-client")
expect("a status without the verbs", change("requests/status.json", ran({**HERE_STATUS, "client": {**HERE_STATUS["client"], "verbs": None}})), 1, "requests/status-verbs")
expect("a ping of the server's broker", change("requests/ping.json", {"exit": 0, "stdout": "batty: Batty Beta's broker on studio is reachable\n", "stderr": ""}), 1, "requests/ping")
expect("a status without a client", change("no-client/unshown-status.json", ran(server_batty, 3)), 1, "no-client/unshown-status-says-why")
expect("a ping without a client that exits 0", change("no-client/unshown-ping.json", {**NO_PING, "exit": 0}), 1, "no-client/unshown-ping")
expect("nobody in front", change("requests/here.json", tree(["T0", "T1"])), 1, "requests/another-session-in-front")
expect("another Mac answered", change("requests/list.json", ran({**json.loads(told()["stdout"]), "answeredBy": {**MAC, "mac": "laptop"}})), 1, "requests/list-answered-by")
expect("an answer that exits 5", change("requests/id.json", {**good()["requests/id.json"], "exit": 5}), 1, "requests/id-exit-code: expected 0, got 5")
expect("an answer that isn't JSON", change("requests/id.json", {**good()["requests/id.json"], "stdout": "batty"}), 1, "requests/id-answers-in-json")
expect("pictures from nowhere", change("requests/backgrounds.json", ran({"images": [{"title": "Orbit"}], "answeredBy": MAC})), 1, "requests/backgrounds")
not_loaded = {**good(), "requests/here-backgrounds.json": "", "requests/here-backgrounds.rc": "4\n", "requests/here-backgrounds.err": (
    "batty: request failed \u2014 the built-in Background Sets catalog hasn't been loaded yet; open Background Sets in Batty once to load it\n")}
NO_PICTURES = "requests/here-backgrounds.json is empty"
expect("Background Sets never opened", not_loaded, 0, "PASSED")
expect("a wrong answer after that", {**not_loaded, "requests/server.json": on_belfry(*[DONE] * 7)}, 1, "requests/server-saw")
expect("another failure with exit 4", {**not_loaded, "requests/here-backgrounds.err": "batty: request failed \u2014 raw.example: it's offline\n"}, 2, NO_PICTURES)
expect("that and another problem", {**not_loaded, "requests/here-backgrounds.err": not_loaded["requests/here-backgrounds.err"].strip() + "; raw.example: it's offline\n"}, 2, NO_PICTURES)
expect("that text with another exit code", {**not_loaded, "requests/here-backgrounds.rc": "5\n"}, 2, NO_PICTURES)
expect("no pictures and no reason", {**not_loaded, "requests/here-backgrounds.err": ""}, 2, NO_PICTURES)
expect("an empty list that exits 0", {**not_loaded, "requests/here-backgrounds.rc": "0\n"}, 2, NO_PICTURES)
expect("no note", change("requests/backgrounds.json", ran({"images": [], "answeredBy": MAC})), 1, "requests/backgrounds-note")
expect("another Session's Reminder", change("requests/reminders.json", ran({"reminders": [{"id": "M9"}], "answeredBy": MAC})), 1, "requests/reminders")
expect("no row in the Bell Feed", change("requests/bells.json", {"entries": []}), 1, "requests/bell")
expect("a row that stays unread", change("requests/bells-after.json", good()["requests/bells.json"]), 1, "requests/bell-cleared")
expect("a Session that can be found", change("requests/other.json", no("invalid", 4, field="session", message="exists")), 1, "requests/another-session-is-no-session")
expect("another Session told", change("requests/other.json", told()), 1, "requests/other-exit-code: expected 4, got 0")
expect("no channel", change("requests/server.json", on_belfry(*[DONE] * 8, controlled=False)), 1, "requests/server-controller")
expect("a request the server lost", change("requests/server.json", on_belfry(*[DONE] * 7)), 1, "requests/server-saw")
expect("a Belfry that doesn't tell", change("requests/server.json", {"id": "r1"}), 1, "requests/server-tells-requests")
# Its own Session is changed at once, and put back.
C = "changes"
for stem in ("renamed", "look", "titled", "background", "muted", "reminded", "cancelled", "unmuted", "background-reset", "title-reset", "look-reset", "name-reset"):
    expect(f"{stem}, asked first", change(f"{C}/{stem}.json", no("waiting", 12, 100)), 1, f"{C}/{stem}-exit-code: expected 0, got 12")
    expect(f"{stem}, and nothing changed", change(f"{C}/{stem}.json", edited(False)), 1, f"{C}/{stem}-changed: expected true, got false")
stopped = {name: content for name, content in good().items() if not name.startswith(f"{C}/") or name.split("/")[1].split(".")[0] in ("meta", "ids", "before")}
expect("an older Batty that asks", {**stopped, f"{C}/renamed.json": no("waiting", 12, 100)}, 1, f"{C}/renamed-exit-code: expected 0, got 12")
expect("a look that didn't take", change(f"{C}/look-again.json", edited()), 1, f"{C}/look-again-changed: expected false, got true")
expect("a look that isn't gone", change(f"{C}/look-reset-again.json", edited()), 1, f"{C}/look-reset-again-changed: expected false, got true")
expect("another color", change(f"{C}/look.json", edited(color="red", symbol="music", themeDark="Nord", themeLight="Nord")), 1, f"{C}/look-says")
expect("a Session that already had it all", change(f"{C}/before.json", looked(**SET)), 1, f"{C}/plain-before")
for label, field in (("name", {"name": "Session"}), ("mute", {"muted": False}), ("Reminder", {"reminder": None}), ("opacity", {"background": None})):
    expect(f"no new {label}", change(f"{C}/during.json", looked("Loop Tab", **{**SET, **field})), 1, f"{C}/session: ")
    expect(f"a {label} left behind", change(f"{C}/after.json", looked(**({} if label == "name" else {k: v for k, v in SET.items() if k in field}), **({"name": "Loop Session"} if label == "name" else {}))), 1, f"{C}/{'name' if label == 'name' else 'session'}-after")
expect("a name that isn't the folder's", change(f"{C}/after.json", looked(name="Somebody")), 1, f"{C}/name-after")
expect("a folder that names no Session", change(f"{C}/after.json", looked()), 0, "PASSED")
expect("no new title", change(f"{C}/during.json", looked(**SET)), 1, f"{C}/tab-title: ")
expect("a title left behind", change(f"{C}/after.json", looked("Loop Tab")), 1, f"{C}/tab-title-after")
expect("another Session renamed", change(f"{C}/during.json", looked("Loop Tab", other="Loop Session", **SET)), 1, f"{C}/other-sessions: ")
expect("another Session left renamed", change(f"{C}/after.json", looked(other="Loop Session")), 1, f"{C}/other-sessions-after")
expect("a Reminder without its text", change(f"{C}/reminders.json", ran({"reminders": [{"id": "M1"}], "answeredBy": MAC})), 1, f"{C}/reminder-listed")
expect("a change that Belfry doesn't know as done", change(f"{C}/server.json", on_belfry(*[DONE] * 7, DETACHED)), 1, f"{C}/server-saw")
expect("a change that Belfry doesn't know of", change(f"{C}/server-half.json", on_belfry(*[DONE] * 6)), 1, f"{C}/server-half-saw")
rang = good()[f"{C}/bells-before.json"]["entries"]
expect("a bell for a change", change(f"{C}/bells.json", {"entries": [*rang, {"id": "B9", "tabID": "T1", "sessionID": "S1"}]}), 1, f"{C}/no-bell")
moved = looked("Loop Tab", **SET)
moved["windows"][0]["selectedSessionID"] = "S2"
expect("another Session in front after a change", change(f"{C}/during.json", moved), 1, f"{C}/during-front")
expect("a scenario that stopped half way", change(f"{C}/during.json", None), 2, f"{C}/during.json is missing")
# Its Session is saved as a Project at once.
P = "project-save"
stopped = {name: content for name, content in good().items() if not name.startswith(f"{P}/") or name.split("/")[1].split(".")[0] in ("meta", "ids", "before", "projects-before", "bells-before")}
expect("an older Batty that asks for the first", {**stopped, f"{P}/mixed.json": no("waiting", 12, 100)}, 1, f"{P}/mixed-at-once: expected true, got false")
expect("an older Batty that asks", change(f"{P}/created.json", no("waiting", 12, 100)), 1, f"{P}/created-exit-code: expected 0, got 12")
reported = looked()
reported["windows"][0]["sessions"][0]["root"]["leaf"]["pane"]["tabs"][1]["workingDirectory"] = "/x/save/work"
expect("a terminal that reported its folder", change(f"{P}/before.json", reported), 1, f"{P}/no-folder-reported")
expect("a mixed Session that is refused", change(f"{P}/mixed.json", no("failed", 4)), 1, f"{P}/mixed-exit-code: expected 0, got 4")
said = json.loads(good()[f"{P}/mixed.json"]["stdout"])
expect("a Tab left out without a word", change(f"{P}/mixed.json", ran({**said, "warnings": []})), 1, f"{P}/mixed-warns")
expect("a Tab of this Mac named", change(f"{P}/mixed.json", ran({**said, "warnings": [said["warnings"][0] + ": T0"]})), 1, f"{P}/mixed-names-no-place")
expect("a mixed Session taken over", change(f"{P}/mixed-list.json", looked(name="Remote Loop mixed 1")), 1, f"{P}/session-unchanged")


def with_mixed(**fields):
    data = good()[f"{P}/projects-mixed.json"]["projects"]
    return change(f"{P}/projects-mixed.json", {"projects": [data[0], {**data[1], **fields}]})


expect("nothing saved of a mixed Session", change(f"{P}/projects-mixed.json", good()[f"{P}/projects-before.json"]), 1, f"{P}/one-mixed-project")
expect("the Tab of this Mac saved too", with_mixed(look={"tabCount": 2}), 1, f"{P}/mixed-has-one-tab")
expect("a folder of this Mac saved", with_mixed(rootPath="/x/loop-front-1"), 1, f"{P}/mixed-folder")
expect("the root saved as the folder", with_mixed(rootPath="/"), 1, f"{P}/mixed-folder")
expect("a mixed Session that is the Project's", with_mixed(isOpen=True), 1, f"{P}/mixed-is-not-open")
expect("a folder of this Mac told", change(f"{P}/taken.json", no("failed", 4, message="a Project with that name exists; nothing was saved. It is in /Users/me/x")), 1, f"{P}/taken-names-no-place")
expect("a second Project of the name", change(f"{P}/taken.json", good()[f"{P}/created.json"]), 1, f"{P}/taken-exit-code: expected 4, got 0")
expect("another reason", change(f"{P}/taken.json", no("failed", 4)), 1, f"{P}/taken-says")
expect("another color saved", change(f"{P}/created.json", ran({**json.loads(good()[f"{P}/created.json"]["stdout"]), "color": "red"})), 1, f"{P}/created-says")
expect("an edit that made one", change(f"{P}/edited.json", ran({"created": True, "changed": True, "color": "teal"})), 1, f"{P}/edited-says")
expect("an edit that names no folder", change(f"{P}/edited.json", ran({"created": False, "changed": True, "color": "teal"})), 1, f"{P}/edited-folder")
expect("an edit that didn't take", change(f"{P}/edited-again.json", ran({"created": False, "changed": True})), 1, f"{P}/edited-again-changed: expected false, got true")
expect("a symbol after a question", change(f"{P}/symbol.json", no("waiting", 12, 100)), 1, f"{P}/symbol-exit-code: expected 0, got 12")
expect("a symbol that took long", change(f"{P}/symbol.json", ran(json.loads(good()[f"{P}/symbol.json"]["stdout"]), seconds=5.1)), 1, f"{P}/symbol-in-time")
expect("a symbol that wasn't told", change(f"{P}/symbol.json", ran({"created": False, "changed": True, "symbol": "folder"})), 1, f"{P}/symbol-says")
expect("an open Session with the old symbol", change(f"{P}/symbol-shown.json", ran({"id": "S1", "symbol": "envelope.fill"})), 1, f"{P}/symbol-shown")
expect("a refusal that doesn't help", change(f"{P}/stranger.json", no("invalid", 4, field="target")), 1, f"{P}/stranger-says")
expect("somebody else's Project", change(f"{P}/stranger.json", good()[f"{P}/edited.json"]), 1, f"{P}/stranger-exit-code: expected 4, got 0")


def with_project(stem, **fields):
    data = good()[f"{P}/{stem}.json"]
    return change(f"{P}/{stem}.json", {"projects": [*data["projects"][:-1], {**data["projects"][-1], **fields}]})


expect("nothing saved", change(f"{P}/projects-created.json", good()[f"{P}/projects-mixed.json"]), 1, f"{P}/one-new-project")
expect("a Project with a server", with_project("projects-created", remote={"rootPath": "/x/save/work"}), 1, f"{P}/folder")
expect("a Project that the server can't see", change(f"{P}/known.json", ran({"projects": [], "server": "test-loop-loop"})), 1, f"{P}/known-on-the-server")
expect("a Project in another folder", with_project("projects-created", rootPath="/x"), 1, f"{P}/folder")
expect("a Project that syncs unasked", with_project("projects-created", shared=True), 1, f"{P}/not-shared")
expect("a folder that an edit didn't store", with_project("projects-after", rootPath="/x/save/work"), 1, f"{P}/saved-folder")
expect("an edit that isn't stored", with_project("projects-after", look={"color": "amber"}), 1, f"{P}/saved-look")
expect("a symbol that isn't stored", with_project("projects-after", look={"color": "teal"}), 1, f"{P}/saved-symbol")
both = good()[f"{P}/projects-after.json"]["projects"]
expect("two Projects", change(f"{P}/projects-after.json", {"projects": [*both, {**both[-1], "id": "J4"}]}), 1, f"{P}/still-one-project")
expect("another Project changed", change(f"{P}/projects-after.json", {"projects": [{**both[0], "look": {"color": "red"}}, *both[1:]]}), 1, f"{P}/other-projects")
expect("a save that Belfry doesn't know as done", change(f"{P}/server.json", on_belfry(*[DONE] * 7, DETACHED)), 1, f"{P}/server-saw")
expect("a Session that isn't the Project's", change(f"{P}/after.json", looked()), 1, f"{P}/session-has-its-name")
end = good()[f"{P}/after.json"]
end["windows"][0]["sessions"][1]["name"] = "Remote Loop save 1"
expect("another Session renamed by a save", change(f"{P}/after.json", end), 1, f"{P}/other-sessions")
end = good()[f"{P}/after.json"]
end["windows"][0]["sessions"][0]["root"]["leaf"]["pane"]["tabs"].append({"id": "T8", "title": "~"})
expect("a Tab opened by a save", change(f"{P}/after.json", end), 1, f"{P}/tabs")
expect("a bell for a save", change(f"{P}/bells.json", {"entries": [{"id": "B9", "tabID": "T1", "sessionID": "S1"}]}), 1, f"{P}/no-bell")
expect("an observer that answers", change("no-client/observed.json", good()["requests/id.json"]), 1, "no-client/observed-exit-code: expected 3, got 0")
expect("a wrong sentence", change("no-client/unshown.json", no("noClient", 3)), 1, "no-client/unshown-message")
expect("a request sent to nobody", change("no-client/server.json", on_belfry(DONE, NOT_SENT, DONE, NOT_SENT, controlled=False)), 1, "no-client/server-saw")
KEEPS = "close-keeps"
expect("a close that ends the terminal", change(f"{KEEPS}/events.txt", log("RemoteTerminalBridge", "live as controller (rebuild)") * 2 + log("RemoteTerminalBridge", "terminate")), 1, f"{KEEPS}/no-end-sent")
expect("a log without the Tab", change(f"{KEEPS}/events.txt", "nothing\n"), 1, f"{KEEPS}/logged")
expect("a terminal that ended", change(f"{KEEPS}/left.json", mine(None, state="exited", controlledHere=False)), 1, f"{KEEPS}/left-runs")
expect("another process", change(f"{KEEPS}/server-closed.json", {"id": "r1", "pid": 7}), 1, f"{KEEPS}/closed-same-process")
expect("a Tab that stayed", change(f"{KEEPS}/after.json", tree(["T0", "T2"])), 1, f"{KEEPS}/tabs-closed")
expect("no answer after coming back", change("no-client/back.json", NOBODY), 1, "no-client/back-exit-code")
expect("a child that its parent's Tab answers", change("child-request/unshown.json", good()["requests/id.json"]), 1, "child-request/unshown-exit-code: expected 3, got 0")
expect("a parent with the child's Tab", change("child-request/parent.json", ran({**WHERE, "tabID": "T2"})), 1, "child-request/parent")
made = {"paneID": "S9", "tabID": "S9", "terminalID": "S9", "created": True}
expect("a split that waits for a click", change("split/created.json", no("waiting", 12, 100)), 1, "split/created: expected 0, got 12")
expect("another id than the terminal's", change("split/created.json", ran({**made, "paneID": "P4"})), 1, "split/one-id")
expect("the command in another folder", change("split/ran.json", {"inFolder": False, "hasTerminal": True}), 1, "split/ran")
expect("a new Pane that only watches", change("split/during-remote.json", {"terminals": [mine("T4", "S9", controlledHere=False)["terminals"][0]], "errors": []}), 1, "split/controlled-here")
expect("a split without a Pane", change("split/during.json", tree(["T0", "T1", "T4"])), 1, "split/one-new-pane")
expect("a Pane in another Session", change("split/during.json", split_tree(session="S2")), 1, "split/same-session")
expect("two new Tabs", change("split/during.json", split_tree("T4", "T5")), 1, "split/one-new-tab")
expect("a bell for a split", change("split/bells.json", {"entries": [{"id": "B1", "tabID": "T1"}]}), 1, "split/asked-nobody")
expect("a running command closed without force", change("split/still-runs.json", ran({"ended": True})), 1, "split/still-runs-exit-code: expected 4, got 0")
expect("a wait for a terminal that isn't its own", change("split/not-its-own.json", ran({"waitResult": "timedOut"}, 10)), 1, "split/not-its-own-exit-code")
expect("the state of an unknown id", change("split/unknown.json", ran({"state": "none"})), 1, "split/unknown-exit-code")
expect("another exit code", change("split/waited.json", ran({"waitResult": "exited", "exitCode": 1}, 9)), 1, "split/waited-for")
expect("a wait that lost the exit code", change("split/waited.json", ran({"waitResult": "tabClosed"}, 10)), 1, "split/waited-exit-code: expected 9, got 10")
expect("a Pane that went with its command", change("split/after.json", tree(["T0", "T1"])), 1, "split/pane-stays")
expect("no output while the command runs", change("split/output-running.json", no("notFound", 4)), 1, "split/output-running-exit-code: expected 0, got 4")
expect("output without the command's line", change("split/output-running.json", printed("S9")), 1, "split/output-running-says")
expect("the gate's line in the output", change("split/output-running.json", printed("S9", "Waiting until you can type here. Then this runs:", "  ./run.sh", "loop-started")), 1, "split/output-running-says")
expect("output that ended with the command", change("split/output-ended.json", no("notFound", 4)), 1, "split/output-ended-exit-code: expected 0, got 4")
expect("output without the last line", change("split/output-ended.json", printed("S9", "loop-started", exitCode=7)), 1, "split/output-ended-says")
expect("the output of a terminal that isn't its own", change("split/output-not-its-own.json", printed("r1", "secret")), 1, "split/output-not-its-own-exit-code: expected 4, got 0")
expect("a Pane that only the user can close", change("split/closed.json", ran({"ended": False, "closed": False})), 1, "split/closed")
expect("a Pane that stays after its close", change("split/left.json", split_tree()), 1, "split/pane-gone")
expect("a close that takes the asking Tab too", change("split/left.json", tree(["T0"])), 1, "split/pane-gone")
expect("a close that is refused", change("split/closed.json", no("notFound", 4)), 1, "split/closed-exit-code: expected 0, got 4")
SW = "split-wait"
expect("another Pane's output", change(f"{SW}/output-running.json", printed("S9", "loop-bell-started")), 1, f"{SW}/output-running-says")
expect("output that lost the exit code", change(f"{SW}/output-ended.json", printed("S8", "loop-late-started", "loop-late-ended")), 1, f"{SW}/output-ended-says")
expect("a split that doesn't wait", change(f"{SW}/waited.json", ran(SPLIT_ID)), 1, f"{SW}/waited-exit-code: expected 9, got 0")
expect("another exit code of the split", change(f"{SW}/waited.json", ran({**SPLIT_ID, "waitResult": "exited", "exitCode": 1}, 9)), 1, f"{SW}/waited-for")
expect("--wait without the terminal's id", change(f"{SW}/waited.json", ran({"waitResult": "exited", "exitCode": 3}, 9)), 1, f"{SW}/one-id")
expect("a wait without an end", change(f"{SW}/timed-out.json", ran({**SPLIT_ID, "waitResult": "exited", "exitCode": 3}, 9)), 1, f"{SW}/timed-out-exit-code: expected 10, got 9")
expect("a wait that never saw the start", change(f"{SW}/timed-out.json", ran({"paneID": "S8", "waitResult": "shellNotReady"}, 10)), 1, f"{SW}/timed-out-says")
expect("a command that went with its wait", change(f"{SW}/running.json", ran({"state": "exited", "exitCode": 143})), 1, f"{SW}/still-running")
expect("a wait that can't be taken up again", change(f"{SW}/late-waited.json", ran({"waitResult": "tabClosed"}, 10)), 1, f"{SW}/late-waited-exit-code: expected 9, got 10")
expect("--notify without a bell", change(f"{SW}/bells.json", {"entries": []}), 1, f"{SW}/rang-with-the-status")
expect("--notify with two bells", change(f"{SW}/bells.json", {"entries": [RANG, {**RANG, "id": "B6"}]}), 1, f"{SW}/rang-with-the-status")
expect("--notify counted twice", change(f"{SW}/bells.json", {"entries": [{**RANG, "repeatCount": 2}]}), 1, f"{SW}/rang-with-the-status")
expect("a bell with another status", change(f"{SW}/bells.json", {"entries": [{**RANG, "title": "run.sh exited 0"}]}), 1, f"{SW}/rang-with-the-status")
expect("a bell without --notify", change(f"{SW}/bells.json", {"entries": [RANG, {**RANG, "id": "B6", "tabID": "T5"}]}), 1, f"{SW}/asked-nobody")
expect("a question for a split that waits", change(f"{SW}/bells.json", {"entries": [RANG, {"id": "B6", "tabID": "T1"}]}), 1, f"{SW}/asked-nobody")
expect("only one of the two Panes", change(f"{SW}/during.json", two_splits("T4")), 1, f"{SW}/two-new-tabs")
expect("a Pane that went with its waited command", change(f"{SW}/after.json", two_splits("T5")), 1, f"{SW}/panes-stay")
expect("a view that Batty can't open", change("view/created.json", no("unsupported", 1)), 1, "view/created-exit-code: expected 0, got 1")
expect("another id than the new view's", change("view/created.json", ran({"paneID": "V8", "created": True})), 1, "view/created-one")
expect("a view that opened nothing", change("view/during.json", tree(["T0", "T1"])), 1, "view/one-new-pane")
expect("another kind of view", change("view/during.json", view_tree(kind="system-metrics")), 1, "view/shows-git-status")
expect("a terminal in place of the view", change("view/during.json", view_tree(tabs=[{"id": "T9"}])), 1, "view/shows-git-status")
expect("a view that takes the focus", change("view/during.json", view_tree(isFocused=True)), 1, "view/focus-stays")
expect("--unique that opens another", change("view/again.json", ran({"paneID": "V8", "created": True})), 1, "view/unique-finds-it")
expect("--unique that says one thing and does another", change("view/still.json", view_tree("V9", "V8")), 1, "view/unique-finds-it")
expect("a question for a view", change("view/bells.json", {"entries": [{"id": "B6", "tabID": "T1"}]}), 1, "view/asked-nobody")
expect("a view with a state", change("view/state.json", ran({"state": "none"})), 1, "view/state-exit-code: expected 4, got 0")
expect("a view that its program can't close", change("view/closed.json", no("notFound", 4)), 1, "view/closed-exit-code: expected 0, got 4")
expect("a view that stays after its close", change("view/left.json", view_tree()), 1, "view/view-gone")
expect("a close that takes the asking Tab too", change("view/left.json", tree(["T0"])), 1, "view/view-gone")
FO = "focus"
expect("a --pane that is refused", change(f"{FO}/second.json", no("invalid", 4)), 1, f"{FO}/second-exit-code: expected 0, got 4")
expect("a --pane that is ignored", change(f"{FO}/during.json", focus_tree(nested=False)), 1, f"{FO}/second-beside-first")
expect("a --pane of nobody that opens", change(f"{FO}/unknown.json", ran(SPLIT_ID)), 1, f"{FO}/unknown-exit-code: expected 4, got 0")
expect("a hide that hides nothing", change(f"{FO}/hidden.json", focus_tree()), 1, f"{FO}/hidden")
expect("a hide that takes the wrong Pane", change(f"{FO}/hidden.json", focus_tree(hidden="P5")), 1, f"{FO}/hidden")
expect("a hide that is refused", change(f"{FO}/hide.json", {**SAID, "exit": 4}), 1, f"{FO}/hide-answer")
expect("a Pane that stays hidden", change(f"{FO}/shown.json", focus_tree(hidden="P4")), 1, f"{FO}/shown")
expect("a show that takes the focus", change(f"{FO}/shown.json", focus_tree(focused="P4")), 1, f"{FO}/showing-moves-no-focus")
expect("a focus that is refused and moves", change(f"{FO}/focused.json", focus_tree(focused="P4")), 1, f"{FO}/focus-stays")
expect("a focus that says it moved", change(f"{FO}/focus.json", SAID), 1, f"{FO}/focus-moved")
expect("a focus that moves", {**change(f"{FO}/focus.json", SAID), f"{FO}/focused.json": focus_tree(focused="P4")}, 0, "PASSED")
expect("a refused focus without the way out", change(f"{FO}/focus.json", {**SAID, "exit": 4}), 1, f"{FO}/focus-refused")
expect("a focus on nobody's Pane", change(f"{FO}/focus-unknown.json", SAID), 1, f"{FO}/unknown-pane")
expect("a question for a focus", change(f"{FO}/bells.json", {"entries": [{"id": "B6", "tabID": "T1"}]}), 1, f"{FO}/asked-nobody")
expect("a Pane that stays after its close", change(f"{FO}/left.json", focus_tree()), 1, f"{FO}/panes-gone")
DS = "dev-servers"
expect("a page that was shared unasked", change(f"{DS}/served.json", server_reply("S8", 4001, "static", waitResult="listening", pageURL="https://x.ts.net:4001/")), 1, f"{DS}/served-shares-nothing")
expect("another program's page", change(f"{DS}/page-started.json", {"answers": True, "isOurs": False}), 1, f"{DS}/started-page")
expect("a file outside the folder", change(f"{DS}/outside.json", {"status": "200"}), 1, f"{DS}/nothing-outside-the-folder")
expect("a second server for the folder", change(f"{DS}/again.json", server_reply("S7", 4003, "static", reused=False)), 1, f"{DS}/the-same-server-again")
expect("a port taken twice", change(f"{DS}/taken.json", server_reply("S7", 4002, "terminal")), 1, f"{DS}/taken-exit-code")
expect("a server that isn't listed", change(f"{DS}/listed.json", ran({"servers": []})), 1, f"{DS}/listed")
expect("a wait that finds nothing", change(f"{DS}/waited.json", {**SAID, "exit": 10, "stdout": "{}"}), 1, f"{DS}/waited-exit-code")
expect("a server that runs on after stop", change(f"{DS}/gone-started.json", {"answers": True, "isOurs": True}), 1, f"{DS}/started-port-is-free")
expect("a server listed after stop", change(f"{DS}/listed-after.json", ran({"servers": [{"serverID": "S8", "port": 4001, "state": "listening"}]})), 1, f"{DS}/listed-no-more")
expect("a server's Pane that stays", change(f"{DS}/left.json", split_tree("T4")), 1, f"{DS}/panes-gone")
expect("a question for a server", change(f"{DS}/bells.json", {"entries": [{"id": "B6", "tabID": "T1"}]}), 1, f"{DS}/asked-nobody")
SN = "session-new"
expect("a Session in another Window or place", change(f"{SN}/during.json", split_tree(session="S3")), 1, f"{SN}/last-in-the-asking-window")
expect("a Tab beside the asking one", change(f"{SN}/during.json", split_tree()), 1, f"{SN}/last-in-the-asking-window")
expect("a second Tab in it", change(f"{SN}/during.json", split_tree("T4", "T5", session="S2")), 1, f"{SN}/one-tab")
expect("a focus that isn't there", change(f"{SN}/created.json", ran({**SPLIT_ID, "sessionID": "S2", "focused": True})), 1, f"{SN}/focused-is-true")
expect("a focus that isn't told", change(f"{SN}/during.json", {**(moved := split_tree(session="S2")), "windows": [{**moved["windows"][0], "selectedSessionID": "S2"}]}), 1, f"{SN}/focused-is-true")
expect("another folder", change(f"{SN}/on-server.json", {"id": "S9", "workingDirectory": "/private/tmp"}), 1, f"{SN}/in-the-folder")
def several(scenario, **files):
    found = good()
    for stem, content in files.items():
        found[f"{scenario}/{stem.replace('_', '-')}.json"] = content
    return found


CL = "closes"
three = ["T0", "T1", "T4"]
self_closed = dict(still=tree(three, "T4"), own=ran({"tabID": "T1", "ended": False, "closed": True}), after_own=tree(["T0", "T4"]), left=tree(["T0", "T4"]))
expect("the asking Tab behind the new one", several(CL, **self_closed), 0, "PASSED (68 scenarios; ")
expect("a --self that ends the terminal", several(CL, **self_closed, own_on_server={"id": "r1", "state": {"exited": {}}}), 1, f"{CL}/own-runs-on")
expect("a --self that takes more", several(CL, **{**self_closed, "left": tree(["T0"])}), 1, f"{CL}/one-tab-gone")
expect("a --self that gives the keys to this Mac", several(CL, own=ran({"tabID": "T1", "ended": False, "closed": True})), 1, f"{CL}/own-exit-code")
expect("a local Tab that closes", several(CL, local=ran({"closed": True})), 1, f"{CL}/local-exit-code")
expect("a local Tab that reads otherwise", several(CL, local=no("notFound", 4, tab="T0")), 1, f"{CL}/a-local-tab-reads-as-unknown")
expect("a mixed Session that closes", several(CL, mixed=ran({"sessionID": "S1"})), 1, f"{CL}/mixed-exit-code")
expect("a Tab that went all the same", several(CL, still=tree(["T1", "T4"], "T1")), 1, f"{CL}/nothing-closed")
expect("a close that ends another's terminal", several(CL, other=ran({"tabID": "T4", "ended": True, "closed": True})), 1, f"{CL}/other-only-disconnects")
expect("a terminal that ended with its Tab", several(CL, other_on_server={"id": "S9", "state": {"exited": {}}}), 1, f"{CL}/other-runs-on")
expect("a Session with another Tab", several(CL, session_before=split_tree("T4", "T5", session="S2")), 1, f"{CL}/alone-in-its-session")
expect("a Session that stays", several(CL, session_left=split_tree(session="S2")), 1, f"{CL}/session-gone")
expect("a Session that takes another Tab along", several(CL, session_left=tree(["T0"])), 1, f"{CL}/session-gone")
expect("a Session that ends its terminal", several(CL, session_on_server={"id": "r2", "state": {"exited": {}}}), 1, f"{CL}/session-runs-on")
expect("a Session that says it ended", several(CL, session_closed=ran({"sessionID": "S2", "closedTabIDs": ["T4"], "ended": True})), 1, f"{CL}/session-only-disconnects")
BE = "bells"
listed_ = lambda *more, others=1: ran({"entries": [{"id": "B1", "tabID": "T4", "title": "Remote loop", "body": "first row", "seen": False}, *more], "others": others})
expect("a jump that goes there", several(BE, jump=ran({"jumped": True, "tabID": "T4"}), after_jump=tree(three, "T4")), 0, "PASSED (68 scenarios; ")
expect("a jump that goes elsewhere", several(BE, jump=ran({"jumped": True, "tabID": "T4"})), 1, f"{BE}/jumped")
expect("a refused jump that moves", several(BE, after_jump=tree(three, "T4")), 1, f"{BE}/jump-stays")
expect("a local Tab's row", several(BE, listed=listed_({"id": "B0", "tabID": "T0"})), 1, f"{BE}/only-its-own-tabs")
expect("a count of other Sessions", several(BE, listed=listed_(others=2)), 1, f"{BE}/others-are-counted")
# Ids, Tabs and rows as a run of 2026-12-29 had them: a Tab that `requests` left is on the same server.
LOCAL, LEFT, ASKED, MADE = "624DBC93-1C14-478F-9DB4-94A9830C548F", "F6939130-8E06-4355-8E2C-4FCD410FF622", "E667B9AD-A828-4368-831E-07F8AEE0ADD9", "B38C8371-46DF-4231-A6BB-8E70FD414CA1"
NEW_ROW = {"id": "8ED9B969-459C-4360-92A1-D2DC6F727034", "tabID": MADE, "title": "Remote loop", "body": "first row", "seen": False}
LEFT_ROW = {"id": "613E8659-B1D5-4D29-B9DF-2A606C96449D", "tabID": LEFT, "title": "Remote loop", "body": "from a remote terminal", "seen": True}
LOCAL_ROW = {"id": "B0", "tabID": LOCAL, "title": "a local row", "seen": True}
FOUR, MADE_ID = [LOCAL, LEFT, ASKED, MADE], "956500CC-6A73-4162-B0AF-D3184DD9CF84"


def left_over(rows=(NEW_ROW, LEFT_ROW), others=0, feed=(NEW_ROW, LEFT_ROW), left_on="test-loop-loop", **files):
    in_feed = [{**row, "sessionID": "S1"} for row in feed]
    shown = tree(FOUR, ASKED)
    return several(BE, **{
        "ids": {"terminal": "1682f9a108e7", "tab": ASKED, "made": MADE_ID, "madeTab": MADE},
        "created": ran({**SPLIT_ID, "paneID": MADE_ID}), "during_remote": on_servers((ASKED, "1682f9a108e7"), (MADE, MADE_ID), also=[(LEFT, "b157f63318ea", left_on)]),
        "notify": ran({"tabID": MADE, "result": "recorded"}), "listed": ran({"entries": list(rows), "others": others}), "all": {"entries": in_feed},
        "after_clear": {"entries": [{**row, "seen": True} for row in in_feed]}, "during": shown, "before_jump": shown, "after_jump": shown, **files})


expect("a row of an earlier Tab on the same server", left_over(), 0, "PASSED (68 scenarios; ")
expect("and a local Tab's row, counted", left_over(feed=(NEW_ROW, LEFT_ROW, LOCAL_ROW), others=1), 0, "PASSED (68 scenarios; ")
expect("a local Tab's row beside it", left_over(rows=(NEW_ROW, LEFT_ROW, LOCAL_ROW), feed=(NEW_ROW, LEFT_ROW, LOCAL_ROW)), 1, f"{BE}/only-its-own-tabs")
expect("a local Tab's row that isn't counted", left_over(feed=(NEW_ROW, LEFT_ROW, LOCAL_ROW)), 1, f"{BE}/others-are-counted: expected 1, got 0")
expect("a row of a Tab on another server", left_over(left_on="another"), 1, f"{BE}/only-its-own-tabs")
expect("that row, counted", left_over(rows=(NEW_ROW,), others=1, left_on="another"), 0, "PASSED (68 scenarios; ")
expect("the earlier Tab's row left out", left_over(rows=(NEW_ROW,)), 1, f"{BE}/every-row-of-its-tabs")
expect("the earlier Tab's row only counted", left_over(rows=(NEW_ROW,), others=1), 1, f"{BE}/every-row-of-its-tabs")
expect("a row given twice", left_over(rows=(NEW_ROW, LEFT_ROW, LEFT_ROW)), 1, f"{BE}/every-row-of-its-tabs")
elsewhere_ = split_tree(LEFT, session="S2")
elsewhere_["windows"][0]["sessions"][0] = tree([LOCAL, ASKED, MADE], ASKED)["windows"][0]["sessions"][0]
expect("a row of the server's Tab in another Session", left_over(during=elsewhere_, all={"entries": [{**NEW_ROW, "sessionID": "S1"}, {**LEFT_ROW, "sessionID": "S2"}]}), 1, f"{BE}/only-its-own-tabs")
expect("an asking terminal that isn't in the list", left_over(during_remote=on_servers((MADE, MADE_ID))), 1, f"{BE}/knows-its-own-tabs")
expect("a list that names no server", left_over(during_remote=on_servers((ASKED, "1682f9a108e7"), (MADE, MADE_ID), server=None)), 1, f"{BE}/knows-its-own-tabs")
expect("a command's Pane that was gone already", several(BE, closed=ran({"ended": True, "closed": False})), 1, f"{BE}/closed: expected true, got false")
expect("a clear that reads all", several(BE, after_clear={"entries": []}), 1, f"{BE}/only-that-row-is-read")
expect("a Tab whose command still runs", several(BE, closed=no("running", 4)), 1, f"{BE}/closed-exit-code: expected 0, got 4")
expect("another Session's bells", several(BE, other_session=ran({"entries": []})), 1, f"{BE}/other-session-exit-code")
expect("a --no-wait that goes through", change(f"{SN}/no-wait.json", SAID), 1, f"{SN}/no-wait-refused")
expect("a Session that is left", change(f"{SN}/left.json", split_tree(session="S2")), 1, f"{SN}/session-gone")
# As in a run of 2026-12-29: the shell's Pane and Session went before the request to close them arrived.
gone_already = ran({"closed": False, "ended": True, "paneID": "S9", "tabID": "S9", "terminalID": "S9"})
expect("a shell whose Session went with it", several(SN, closed=gone_already), 0, "PASSED (68 scenarios; ")
expect("a shell's Session that stays", several(SN, closed=gone_already, left=split_tree(session="S2")), 1, f"{SN}/closed: expected true, got false")
expect("a shell's Tab that moved to another Session", several(SN, closed=gone_already, left=split_tree()), 1, f"{SN}/closed: expected true, got false")
expect("the Session that stays without that Tab", several(SN, closed=gone_already, left=split_tree("T5", session="S2")), 1, f"{SN}/closed: expected true, got false")
expect("gone, but the shell wasn't ended", several(SN, closed=ran({"closed": False, "ended": False})), 1, f"{SN}/closed: expected true, got false")
expect("gone, and nobody knows", several(SN, closed=ran({"ended": True})), 1, f"{SN}/closed: expected true, got null")
expect("a question for a Session", change(f"{SN}/bells.json", {"entries": [{"id": "B6", "tabID": "T4"}]}), 1, f"{SN}/asked-nobody")
TN = "tab-new"
expect("a Tab that waits for a click", change(f"{TN}/front.json", no("waiting", 12, 100)), 1, f"{TN}/front-exit-code: expected 0, got 12")
expect("another id than the new Tab's terminal", change(f"{TN}/back.json", ran({**SPLIT_ID, "tabID": "T5"})), 1, f"{TN}/back-one-id")
expect("a background command that waits to be seen", change(f"{TN}/ran.json", {"back": False}), 1, f"{TN}/background-ran-unseen")
expect("a new Tab that only watches", change(f"{TN}/during-remote.json", {"terminals": [mine("T4", "S8", controlledHere=False)["terminals"][0], mine("T5", "S9")["terminals"][0]], "errors": []}), 1, f"{TN}/controlled-here")
expect("only one new Tab", change(f"{TN}/during.json", tree(["T0", "T1", "T4"])), 1, f"{TN}/two-new-tabs")
expect("a Tab in a Pane of its own", change(f"{TN}/during.json", split_tree("T4", "T5")), 1, f"{TN}/no-new-pane")
expect("Tabs beside the asking one, not last", change(f"{TN}/during.json", tree(["T1", "T4", "T5", "T0"], "T4")), 1, f"{TN}/last-in-the-asking-pane")
expect("a new Tab that isn't selected", change(f"{TN}/selected.json", tree(["T0", "T1", "T4"], "T1")), 1, f"{TN}/first-selected")
expect("a background Tab that is selected", change(f"{TN}/during.json", tree(["T0", "T1", "T4", "T5"])), 1, f"{TN}/background-not-selected")
expect("a question for a Tab", change(f"{TN}/bells.json", {"entries": [{"id": "B6", "tabID": "T1"}]}), 1, f"{TN}/asked-nobody")
expect("the other Tab's exit code", change(f"{TN}/back-waited.json", ran({"waitResult": "exited", "exitCode": 5}, 9)), 1, f"{TN}/back-waited-for")
expect("a wait for a Tab that isn't found", change(f"{TN}/front-waited.json", no("notFound", 4)), 1, f"{TN}/front-waited-exit-code: expected 9, got 4")
expect("a Tab that went with its command", change(f"{TN}/after.json", tree(["T0", "T1", "T4"])), 1, f"{TN}/tabs-stay")
expect("a Tab that only the user can close", change(f"{TN}/closed.json", ran({"ended": False, "closed": False})), 1, f"{TN}/closed")
expect("a Tab that stays after its close", change(f"{TN}/left.json", tree(["T0", "T1", "T4", "T5"], "T4")), 1, f"{TN}/tab-gone")
expect("a close that takes the other new Tab too", change(f"{TN}/left.json", tree(["T0", "T1"])), 1, f"{TN}/tab-gone")
expect("a terminal that doesn't exist, shown", change("show/unknown.json", good()["show/itself.json"]), 1, "show/unknown-exit-code: expected 4, got 0")
expect("no word on whether it's there", change("show/unknown.json", no("failed", 4, message="there is no such terminal, or this Mac may not see it")), 1, "show/unknown-says")
expect("the asking one not brought forward", change("show/itself.json", showed(OWN_ENTRY)), 1, "show/shown-already")
expect("asked about the terminal itself", change("show/itself.json", no("waiting", 12, 100)), 1, "show/itself-exit-code: expected 0, got 12")
expect("opened a second time", change("show/itself.json", showed({**OWN_FRONT, "state": "opened", "tabID": "T9"}, changed=True)), 1, "show/shown-already")
expect("the answer's old form", change("show/itself.json", ran({"terminalID": "r1", "tabID": "T1", "paneID": "P1", "role": "controller", "changed": False})), 1, "show/shown-already")
expect("an entry with another Pane", change("show/itself.json", showed({**OWN_FRONT, "paneID": "P9"})), 1, "show/shown-already")
expect("only one of the bad ids named", change("show/none-left.json", no("failed", 4, message=NONE_LEFT.replace("no-such-terminal-2: ", ""))), 1, "show/none-left-names-both")
expect("none left, and exit 14", change("show/none-left.json", no("failed", 14, message=NONE_LEFT)), 1, "show/none-left-exit-code: expected 4, got 14")
expect("a question with none left", change("show/none-left.json", no("waiting", 12, 100)), 1, "show/none-left-exit-code: expected 4, got 12")
expect("some left out, and exit 0", change("show/partly.json", showed(OWN_FRONT, NO_ENTRY)), 1, "show/partly-exit-code: expected 14, got 0")
expect("one left out without a word", change("show/partly.json", showed(OWN_FRONT, code=14)), 1, "show/partly-says")
expect("one id answered twice", change("show/partly.json", showed(OWN_FRONT, NO_ENTRY, OWN_ENTRY, code=14)), 1, "show/partly-says")
expect("the wrong reason", change("show/partly.json", showed(OWN_FRONT, {**NO_ENTRY, "reason": "ended"}, code=14)), 1, "show/partly-says")
expect("nine ids asked about", change("show/too-many.json", BUSY), 1, "show/too-many-exit-code: expected 1, got 4")
expect("nine ids refused for another reason", change("show/too-many.json", {"exit": 1, "stdout": "", "stderr": "batty: it can't connect"}), 1, "show/too-many-says")
expect("nine ids sent", change("show/too-many-after.json", on_belfry(*[DONE] * 5)), 1, "show/too-many-not-sent")
expect("a server that lists no request at all", {**good(), "show/too-many-before.json": on_belfry(), "show/too-many-after.json": on_belfry()}, 1, "show/too-many-server-tells")
expect("a Tab opened by what was refused", change("show/quiet.json", tree(["T0", "T1", "T4"])), 1, "show/quiet-tabs")
expect("a Pane opened by what was refused", change("show/quiet.json", two_splits("T4")), 1, "show/quiet-")
expect("an asking Tab that isn't in the list", change("show/before.json", tree(["T0"])), 1, "show/asking-tab-has-a-pane")
expect("a child that shows itself", change("show/child-itself.json", good()["show/itself.json"]), 1, "show/child-itself-exit-code: expected 3, got 0")
expect("an older Batty that asks", change("show/shown.json", no("waiting", 12, 100)), 1, "show/shown-exit-code: expected 0, got 12")
expect("a terminal that only opens to watch", change("show/shown.json", showed({**CHILD_ENTRY, "role": "observer"}, changed=True)), 1, "show/opened")
expect("opened, and nothing changed", change("show/shown.json", showed(CHILD_ENTRY)), 1, "show/opened")
expect("opened without a Tab id", change("show/shown.json", showed({**CHILD_ENTRY, "tabID": None}, changed=True)), 1, "show/opened-has-tab-id")
expect("an answer before the Tab is there", change("show/during.json", tree(["T0", "T1"])), 1, "show/one-new-tab")
expect("a new Tab at the end", change("show/during.json", tree(["T1", "T0", "T4"])), 1, "show/right-after-the-asking-one")
expect("a new Tab that isn't selected", change("show/during.json", tree(["T0", "T1", "T4"], "T1")), 1, "show/in-front")
expect("a Pane instead of a Tab", change("show/during.json", two_splits("T4")), 1, "show/no-new-pane")
for file in ("during", "several-during"):
    front = good()[f"show/{file}.json"]
    front["windows"][0]["selectedSessionID"] = "S2"
    expect("another Session in front after a show", change(f"show/{file}.json", front), 1, f"show/{'' if file == 'during' else 'several-first-'}in-front")
expect("a shown terminal that nobody controls", change("show/during-remote.json", {"terminals": [mine("T4", "r2", controlledHere=False)["terminals"][0]], "errors": []}), 1, "show/controlled-here")
expect("the same terminal opened twice", change("show/again.json", showed({**CHILD_ENTRY, "tabID": "T6"}, changed=True)), 1, "show/again-says")
expect("a second Tab for it", change("show/again-list.json", tree(["T0", "T1", "T4", "T6"], "T1")), 1, "show/again-tabs")
expect("one left out of several, and exit 0", change("show/several.json", {**good()["show/several.json"], "exit": 0}), 1, "show/several-exit-code: expected 14, got 0")
expect("the child twice", change("show/several.json", showed(CHILD_ENTRY, NO_ENTRY, CHILD_ENTRY, OWN_ENTRY, changed=True, code=14)), 1, "show/several-says")
expect("several as Tabs in spite of --split", change("show/several-during.json", tree(["T0", "T1", "T5"], "T1")), 1, "show/several-one-new-pane")
expect("two new Panes for one terminal", change("show/several-during.json", two_splits("T5", "T6")), 1, "show/several-one-new-tab")
for tab in ("T1", "T4", "T5"):
    expect("a bell for a show", change("show/bells.json", {"entries": [{"id": "B2", "tabID": tab}]}), 1, "show/asked-nobody")
expect("no terminal to show", change("show/created.json", {"exit": 1, "stdout": "", "stderr": ""}), 1, "show/created: expected 0, got 1")
for name in ("none-left", "partly", "too-many", "too-many-before", "too-many-after", "quiet", "shown", "during", "during-remote", "again", "again-list", "several-before",
             "several", "several-during", "bells"):
    expect(f"no {name}", change(f"show/{name}.json", None), 2, f"show/{name}.json is missing")

F = "terminal-show-front"
hidden = tree(["T0", "T1", "T4"])
hidden["windows"][0]["sessions"][0]["root"]["leaf"]["pane"]["isHidden"] = True
for what, file, value, says in (
        ("a terminal that opens behind", "during", elsewhere(("T0", "T1", "T4")), "in-front"),
        ("one whose Tab isn't active", "during", tree(["T0", "T1", "T4"], "T1"), "in-front"),
        ("one in a hidden Pane", "during", hidden, "in-front"),
        ("one that stays behind the second time", "again-during", elsewhere(("T0", "T1", "T4")), "again-in-front"),
        ("a second Tab for it", "again-during", tree(["T0", "T1", "T4", "T6"], "T4"), "again-tabs"),
        ("an answer that says it isn't in front", "shown", showed({**CHILD_ENTRY, "focused": False, "message": "a dialog is open in Batty"}, changed=True), "opened"),
        ("an older Batty, which doesn't say", "shown", showed({k: v for k, v in CHILD_ENTRY.items() if k != "focused"}, changed=True), "opened"),
        ("a Batty that asks first", "shown", no("waiting", 12, 100), "shown-exit-code: expected 0, got 12"),
        ("one opened again", "again", showed(CHILD_ENTRY, changed=True), "again-says"),
        ("a slow answer", "shown", {**showed(CHILD_ENTRY, changed=True), "seconds": 9.5}, "shown-in-time"),
        ("no time for an answer", "again", {k: v for k, v in showed({**CHILD_ENTRY, "state": "shown"}).items() if k != "seconds"}, "again-in-time"),
        ("no Session in front before", "before", tree(["T0", "T1"]), "behind-before"),
        ("an answer after more than three seconds", "again", {**showed({**CHILD_ENTRY, "state": "shown"}), "seconds": 3.1}, "again-in-time"),
        ("the same Session in front", "before", with_focus(tree(["T0", "T1"]), "another"), "front-session"),
        ("the same Session in front the second time", "again-before", with_focus(tree(["T0", "T1", "T4"]), "another"), "again-front-session"),
        ("an empty screen", "cursor", {"row": 1}, "cursor-row"),
        ("something sent unasked", "stray", {"text": "x"}, "sent-nothing-unasked"),
        ("one that nobody controls", "during-remote", {"terminals": [mine("T4", "r2", controlledHere=False)["terminals"][0]], "errors": []}, "controlled-here"),
        ("a bell", "bells", {"entries": [{"id": "B2", "tabID": "T4"}]}, "asked-nobody")):
    expect(f"{what} ({F})", change(f"{F}/{file}.json", value), 1, f"{F}/{says}")
for name in ("before", "shown", "during", "during-remote", "cursor", "stray", "again-before", "again", "again-during", "bells"):
    expect(f"no {name} ({F})", change(f"{F}/{name}.json", None), 2, f"{F}/{name}.json is missing")


# Tabs that nobody has looked at since a relaunch.
def unseen_change(name, **fields):
    return change(name, {**good()[name], **fields})


expect("a Tab that waits to be shown", {**unseen_change("unshown/server-after.json", controller=None), "unshown/remote.json": mine(controlledHere=False)}, 1,
       "unshown/controlled: expected true, got false")
expect("a program that was resized", unseen_change("unshown/server-unshown.json", columns=80, rows=24), 1, "unshown/not-resized: expected [120, 40], got [80, 24]")
expect("another process", unseen_change("unshown/server-unshown.json", pid=10), 1, "unshown/same-process")
expect("the Tab came to the front", change("unshown/after.json", tree(["T0", "T1"])), 1, "unshown/not-selected")
expect("no row for the notification", change("unshown/bells.json", {"entries": good()["unshown/bells.json"]["entries"][:1]}), 1, "unshown/bell: expected [true], got []")
expect("two rows for one notification", change("unshown/bells.json", {"entries": good()["unshown/bells.json"]["entries"] * 2}), 1, "unshown/bell: expected [true], got [true, true]")
expect("no row for batty notify", change("unshown/bells.json", {"entries": good()["unshown/bells.json"]["entries"][1:]}), 1, "unshown/notify")
expect("batty notify that failed", change("unshown/notify.json", {"exit": 3}), 1, "unshown/answered: expected 0, got 3")
expect("an old alert that rings when shown", change("unshown/bells-after.json", {"entries": [*good()["unshown/bells.json"]["entries"], {"id": "B3", "tabID": "T1", "source": "osc"}]}), 1,
       'unshown/quiet: expected [], got ["B3"]')
expect("an unshown Tab that reads as empty", change("unshown/early.rc", "0\n"), 1, 'unshown/early-exit-code: expected "4", got "0"')
expect("a doubled line when shown", change("unshown/screen.json", {"tabID": "T1", "lines": ["loop-1", "loop-1", "loop-2", "loop-3", "loop-4"]}), 1, "unshown/screen")
expect("lost output when shown", change("unshown/cursor.json", drawn(3)["cursor.json"]), 1, "unshown/cursor-row: expected 5, got 4")
expect("control taken from another device", unseen_change("unshown-elsewhere/server-after.json", controlledBy={"device": {"name": "studio", "keyHash": "aa"}}), 1,
       "unshown-elsewhere/server-after-keeps-control")
expect("control taken later", unseen_change("unshown-elsewhere/server-end.json", controlledBy={"device": {"name": "studio", "keyHash": "aa"}}), 1, "unshown-elsewhere/server-end-keeps-control")
expect("control taken and given back", change("unshown-elsewhere/holder.txt", "controls\nlost\n"), 1, "unshown-elsewhere/never-lost-control")
expect("a try to take control", change("unshown-elsewhere/events.txt", log("RemoteTerminalBridge", "opening as controller (ifUncontrolled)")), 1, "unshown-elsewhere/never-asked-for-control")
expect("a Tab that doesn't watch", unseen_change("unshown-elsewhere/server-end.json", observerCount=0), 1, "unshown-elsewhere/observes: expected 1, got 0")
expect("an observer that hears nothing", change("unshown-elsewhere/bells.json", {"entries": []}), 1, "unshown-elsewhere/bell")
expect("the same device again", unseen_change("unshown-elsewhere/taken.json", controlledBy={"device": {"name": "studio", "keyHash": "aa"}}), 1, "unshown-elsewhere/taken-by-another")
ended_tab = change("unshown-ended/closed-took.json", {"seconds": 4.9})
result = expect("a slow answer in the VM", ended_tab, 0, "PASSED")
assert next(s for s in result["scenarios"] if s["name"] == "unshown-ended")["notes"] == ["closed took 4.9 s; judged only on a Mac with a display"]
BETA = {"scenarios": "unshown-ended"}
BY_ITSELF = {"unshown-ended/meta.json": {"pidBefore": "300", "pidAfter": "301", "seconds": 9, "done": True}}
expect("quick answers on this Mac", {**good(), **BY_ITSELF}, 0, "PASSED (1 scenario", "--level", "beta", **BETA)
expect("a slow answer on this Mac", {**ended_tab, **BY_ITSELF}, 1, 'unshown-ended/answers-over-1-s: expected [], got [["closed", 4.9]]', "--level", "beta", **BETA)
expect("a Mac that is slow anyway", {**ended_tab, **BY_ITSELF, "unshown-ended/idle-2-took.json": {"seconds": 0.7}}, 2, "too busy to judge", "--level", "beta", **BETA)
expect("an answer without a time", change("unshown-ended/answer-3-took.json", {}), 2, "answer-3-took.json has no seconds")
expect("an ended Tab that is lost", change("unshown-ended/after.json", {"windows": [{"id": "W1", "selectedSessionID": "S2", "sessions": []}]}), 1, "unshown-ended/tab-is-back")
expect("another exit code", change("unshown-ended/remote.json", mine(state="exited", exitCode=0)), 1, "unshown-ended/ended")
expect("a Tab that doesn't say that it ended", change("unshown-ended/events.txt", ""), 1, "unshown-ended/says-it-ended")
expect("an ended Tab that stays", change("unshown-ended/answer-6.json", tree(["T0", "T1"])), 1, "unshown-ended/tab-closed")

# What the runner asked again, because the VM has no display.
again = {**good(), "project-ended-tab/display-waits.txt": "tab-closed: batty tab close\n", "project-ended-tab/tab-closed-first.rc": "13\n"}
result = expect("a call that waited for the display", again, 0, "PASSED")
assert next(s for s in result["scenarios"] if s["name"] == "project-ended-tab")["notes"] == ["asked twice, macOS waited for the display: tab-closed: batty tab close"]
assert not [s["name"] for s in result["scenarios"] if s["name"] != "project-ended-tab" and s.get("notes")]
expect("asked again after another refusal", {**again, "project-ended-tab/tab-closed-first.rc": "4\n"}, 2, "names a call that wasn't refused")
expect("asked again without its first answer", {k: v for k, v in again.items() if not k.endswith("-first.rc")}, 2, "tab-closed-first.rc is missing")
unanswered = {**good(), "unshown-ended/display-waits.txt": "answer-1: batty list --json\n", "unshown-ended/answer-1-first.rc": "5\n"}
result = expect("a list that got no answer", unanswered, 0, "PASSED")
assert "asked twice, macOS waited for the display: answer-1: batty list --json" in next(s for s in result["scenarios"] if s["name"] == "unshown-ended")["notes"]
unread = {**good(), "view-only/display-waits.txt": "screen: batty pane output\n", "view-only/screen-first.rc": "5\n"}
result = expect("a screen that got no answer", unread, 0, "PASSED")
assert "asked twice, macOS waited for the display: screen: batty pane output" in next(s for s in result["scenarios"] if s["name"] == "view-only")["notes"]
unclosed = {**good(), "project-commands/display-waits.txt": "view-closed: batty pane close\n", "project-commands/view-closed-first.rc": "5\n"}
expect("a Pane whose closing got no answer", unclosed, 2, "names a call that wasn't refused")
twice = {**again, "project-ended-tab/display-waits.txt": "first-tab: batty tab focus\n" * 2, "project-ended-tab/first-tab-first.rc": "13\n", "project-ended-tab/first-tab-first-2.rc": "13\n"}
expect("two second tries under one name", twice, 0, "PASSED")
expect("two under one name, with one first answer", {k: v for k, v in twice.items() if not k.endswith("-first-2.rc")}, 2, "first-tab-first-2.rc is missing")
often = {**again, "project-ended-tab/display-waits.txt": "".join(f"call-{i}: batty list --json\n" for i in range(4)), **{f"project-ended-tab/call-{i}-first.rc": "13\n" for i in range(4)}}
expect("four second tries in one scenario", often, 2, "4 calls were asked again")
expect("a change that got no answer", {**again, "project-ended-tab/tab-closed-first.rc": "5\n"}, 2, "names a call that wasn't refused")
expect("asked again on this Mac", {**good(), **BY_ITSELF, "unshown-ended/display-waits.txt": "closed: batty tab close\n", "unshown-ended/closed-first.rc": "13\n"}, 2,
       "only the VM has no display", "--level", "beta", **BETA)

expect("five at a time", change("unshown-many/events.txt", openings(5)), 1, "unshown-many/four-at-a-time")
expect("one that never opened", change("unshown-many/events.txt", openings(4, 11)), 1, "unshown-many/opened: expected 12, got 11")
one_less = good()["unshown-many/remote.json"]
one_less["terminals"][7]["controlledHere"] = False
expect("one without control", change("unshown-many/remote.json", one_less), 1, 'unshown-many/controlled: expected [], got ["r7"]')
# A terminal that an agent's terminal started, and that asks.
Y, A = "needs-you", "needs-you-alone"
for name, own in ((Y, icon(CALM)), (A, icon(ALONE))):
    expect("no color", change(f"{name}/icon.txt", own), 1, f'{name}/accent: expected {{"active": ')
expect("a color that stays", change(f"{Y}/icon.txt", icon(ASKS)), 1, f'{Y}/plain-again: expected {{"active": 1, "disconnected": 0, "needsYou": 0, "tint": "plain"}}, got "never"')
expect("a color that only a click clears", change(f"{A}/icon.txt", icon(ALONE, ALONE_ASKS)), 1, f"{A}/plain-again")
expect("two that ask", change(f"{Y}/icon.txt", icon((3, 2, "accent"), CALM, ASKS, CALM)), 1, f"{Y}/accent")
expect("counted without needing you", change(f"{Y}/icon.txt", icon(ASKS, (2, 0, "plain"), ASKS, CALM)), 1, f"{Y}/plain-again")
expect("an ended one still counts", change(f"{Y}/icon.txt", icon(ASKS, CALM, ASKS)), 1, f"{Y}/ended-is-out")
expect("an ended one listed", change(f"{Y}/icon.txt", icon(ASKS, CALM, ASKS, (2, 0, "plain"))), 1, f"{Y}/ended-is-out")
expect("asked once more by itself", change(f"{A}/icon.txt", icon(ALONE, ALONE_ASKS, ALONE, ALONE_ASKS)), 1, f"{A}/nothing-else")
result = expect("a line that came late", change(f"{Y}/icon.txt", icon(CALM, ASKS, CALM, ASKS, CALM)), 0, "PASSED (68 scenarios; ")
expect("orange for an agent's terminal", change(f"{A}/icon.txt", icon(ALONE, ALONE_ASKS, (0, 0, "warning"), ALONE)), 1, f"{A}/never-orange")
expect("orange", change(f"{Y}/icon.txt", icon(ASKS, CALM, ASKS, (1, 0, "warning"), CALM)), 1, f"{Y}/never-orange")
for name in (Y, A):
    expect("a bell for it", change(f"{name}/bells.json", {"entries": [{"id": "B1", "tabID": "T1"}, {"id": "B0", "tabID": "T0"}]}), 1, f"{name}/no-bell")
    expect("a Tab nobody opened", change(f"{name}/after.json", tree(["T0", "T1", "T2"])), 1, f"{name}/no-tab")
    expect("a question that Belfry refused", change(f"{name}/asked.json", {"exit": 1}), 1, f"{name}/asked-exit-code: expected 0, got 1")
    expect("an app that says nothing of its button", {**good(), f"{name}/icon-before.txt": "", f"{name}/icon.txt": ""}, 2, "has no state of the button")
for wrong in ({"own": True}, {"disconnected": True}, {"openTabID": "T2"}, {"attention": "none"}, {"state": "exited"}):
    files = good()
    files[f"{Y}/remote.json"]["terminals"][1].update(wrong)
    expect(f"a child with {wrong}", files, 1, f"{Y}/child-in-list")


# A Project that its server keeps running.
def on_disk(found):
    return json.dumps(ran_there(found)[1])


six = [*terms(SHELLS), *terms(SHELLS, 4, "s2")]
O, theirs_ = "project-open", {"id": "J9", "name": "Remote Loop private 1", "folder": "/x/private", "isOpen": False, "opens": True}
listed_ = json.loads(good()[f"{O}/listed.json"]["stdout"])
expect("nothing listed", change(f"{O}/listed.json", ran({**listed_, "projects": []})), 1, f"{O}/listed")
expect("one of this Mac's listed", change(f"{O}/listed.json", ran({**listed_, "projects": [*listed_["projects"], theirs_]})), 1, f"{O}/only-this-servers")
earlier_ = {**theirs_, "name": "Remote Loop save 1"}
expect("one that an earlier scenario saved", change(f"{O}/listed.json", ran({**listed_, "projects": [earlier_, *listed_["projects"]]})), 0, "PASSED")
expect("one of the user's listed", change(f"{O}/listed.json", ran({**listed_, "projects": [*listed_["projects"], {**theirs_, "name": "Taxes"}]})), 1, f"{O}/only-this-servers")
expect("one of this Mac's named", change(f"{O}/listed.json", {**ran(listed_), "stderr": "not listed: Remote Loop private 1"}), 1, f"{O}/names-the-other")
expect("a folder of this Mac named", change(f"{O}/listed.json", {**ran(listed_), "stderr": "no folder at /Users/me/Public"}), 1, f"{O}/names-its-folder")
expect("an Open that waits for the user", change(f"{O}/first.json", no("failed", 4)), 1, f"{O}/first-exit-code: expected 0, got 4")
selected_ = {f"{O}/first.json": inside_opened(True, True), f"{O}/second.json": inside_opened(False, True), **{f"{O}/{stem}.json": project_list("A", *PLACED) for stem in ("during", "after")}}
expect("an Open that is selected and says so", {**good(), **selected_}, 0, "PASSED")
expect("an Open that only says it is in front", change(f"{O}/first.json", inside_opened(True, True)), 1, f"{O}/during-front")
expect("an Open that doesn't say", change(f"{O}/first.json", inside_opened(True, None)), 1, f"{O}/first: expected")
expect("another Session in front", change(f"{O}/during.json", project_list("A", *PLACED)), 1, f"{O}/during-front")
for ident, code, said in (("p", 0, "PASSED"), ("Q", 1, f"{O}/first: expected")):
    expect(f"the Project's id as {ident}", change(f"{O}/first.json", ran({**json.loads(inside_opened(True)["stdout"]), "id": ident})), code, said)
expect("a second Open that made one", change(f"{O}/second.json", inside_opened(True)), 1, f"{O}/second: expected")
twice_ = behind_front()
twice_["windows"][0]["sessions"].append({"id": "A2"})
expect("a second Session", change(f"{O}/after.json", twice_), 1, f"{O}/no-second-session")
expect("no Session", change(f"{O}/during.json", tree(["T0"])), 1, f"{O}/one-session: expected 1, got 0")
expect("other Tabs", change(f"{O}/shown-list.json", project_list("A", SHELLS)), 1, f"{O}/names")
expect("the other one opened", change(f"{O}/private.json", inside_opened(True)), 1, f"{O}/private-exit-code: expected 4, got 0")
expect("an answer that tells them apart", change(f"{O}/private.json", no("invalid", 4, field="name", message="it opens on this Mac")), 1, f"{O}/same-refusal")
expect("a hint that tells them apart", change(f"{O}/invented.json", {**no("invalid", 4, field="name"), "stderr": "batty: unknown\n"}), 1, f"{O}/same-text")
expect("a Project that ended at once", change(f"{O}/server-run.json", ran_there(terms(SHELLS, Tests=1))[0]), 1, f"{O}/server-runs")
expect("terminals beside the run", change(f"{O}/server-all.json", on_disk(six)), 1, f"{O}/server-terminals")
expect("a second start", change(f"{O}/server-again-all.json", on_disk(six)), 1, f"{O}/nothing-new-on-server")
expect("Batty Beta came forward", change(f"{O}/front-after.txt", '"CFBundleIdentifier"="co.sstools.Batty.beta"\n'), 1, f"{O}/came-forward")
expect("a request that nobody answered", change(f"{O}/server-requests.json", on_belfry(*[DONE] * 4, DETACHED)), 1, f"{O}/server-saw")
expect("a bell", change(f"{O}/bells.json", {"entries": [{"id": "B1", "tabID": "T1"}]}), 1, f"{O}/no-bell")
for name, stem in (("project-start", "server-again"), ("project-relaunch", "server-again"), ("project-again", "server-again")):
    expect(f"{name}: a second set of terminals", change(f"{name}/{stem}-all.json", on_disk(six)), 1, f"{name}/nothing-new-on-server")
expect("two sets at the first Open", change("project-start/server-all.json", on_disk(six)), 1, "project-start/server-terminals: expected [3, true], got [6, false]")
expect("a terminal outside the run", change("project-dropped/answer-server-all.json", on_disk(terms([f"Tab {n}" for n in range(1, 14)]))), 1, "project-dropped/answer-server-terminals")
expect("a start that was repeated beside the first", change("project-dropped/request-server-all.json", on_disk([*terms(SHELLS), *terms(tuple("abcdefghi"), 4, "s2")])), 1,
       "project-dropped/request-server-one-start: expected 1, got 2")
expect("nothing got lost", change("project-dropped/answer-lost.txt", ""), 1, 'project-dropped/answer-lost: expected ["answer", true], got ["", false]')
expect("only a refusal got lost", change("project-dropped/answer-lost.txt", "answer 512\n"), 1, 'project-dropped/answer-lost: expected ["answer", true], got ["answer", false]')
expect("a start that ended in an alert", change("project-dropped/answer.json", ""), 2, "project-dropped/answer.json is empty")
expect("an attach that says it started", change("project-again/again.json", opened("B")), 1, "project-again/again-opened: expected [true, true, null], got [true, false, null]")
expect("a start that says it attached", change("project-start/first.json", opened("A", True)), 1, "project-start/first-opened")
expect("a note", change("project-elsewhere/first.json", {**opened("A", True), "note": "it doesn't let this Mac control"}), 1, "project-elsewhere/first-opened")
expect("a Project that opens on its server by itself", change("project-start/here-remote.json", in_batty(terms(SHELLS))), 1, "project-start/here-is-here: expected [0, []], got [3, []]")
expect("an Open here that starts it on the server", change("project-start/here-all.json", on_disk(terms(SHELLS))), 1, "project-start/here-is-here")
expect("a server saved by an Open there", change("project-start/listed.json", {"projects": [{"id": "P", "rootPath": "/x/start", "opensOn": "remote"}]}), 1, "project-start/saves-no-server")
expect("a second Session", change("project-start/again.json", opened("B")), 1, "project-start/again-focused")
expect("a Tab without its terminal", change("project-start/remote.json", in_batty(terms(SHELLS[:2]))), 1, "project-start/remote-one-tab-each")
doubled = in_batty(terms(SHELLS))
doubled["terminals"][1]["openTabID"] = "tab-t1"
expect("two terminals in one Tab", change("project-relaunch/remote-again.json", doubled), 1, "project-relaunch/remote-again-one-tab-each")
expect("Tabs in other places", change("project-relaunch/again-list.json", project_list("B", ("Shell", "Tests"), ("Server",))), 1, "project-relaunch/names")
expect("a lost name", change("project-again/again-list.json", project_list("B", ("Server", "Tests"))), 1, "project-again/names")
expect("a Tab that came back after its end", change("project-again/server-again-run.json", ran_there(terms(SHELLS))[0]), 1, "project-again/")
expect("a terminal that ended by itself", change("project-start/server-closed-run.json", ran_there(terms(SHELLS, Tests=1))[0]), 1, "project-start/server-closed-running: expected 3, got 2")
expect("the ended run again", change("project-ended/server-again-run.json", ran_there(terms(SHELLS, 4, "s2"))[0]), 1, "project-ended/another-run")
expect("a Session for a frozen server", change("project-frozen/after.json", tree(["T0", "T1"])), 1, "project-frozen/nothing-opened")
expect("a frozen server that got a start", change("project-frozen/server-frozen-all.json", on_disk(terms(SHELLS))), 1, "project-frozen/nothing-started")
expect("another sentence", change("project-frozen/frozen.err", "batty: it may have started\n"), 1, "project-frozen/frozen-says")
expect("two Macs, two starts", change("project-twice/server-all.json", on_disk(six)), 1, "project-twice/terminals: expected [3, true], got [6, false]")
expect("two Sessions for two calls", change("project-twice/one.json", opened("B")), 1, "project-twice/one-session: expected 1, got 2")
expect("both say they started it", change("project-twice/two.json", opened("A")), 1, "project-twice/one-of-them-started-it: expected true, got false")
expect("a program that ran twice", change("project-elsewhere/starts-2.txt", "77\n78\n"), 1, "project-elsewhere/each-ran-once: expected [1, 1, 1], got [1, 2, 1]")
expect("a command typed again", change("project-elsewhere/stray-3.json", {"text": "echo loop-3\n"}), 1, "project-elsewhere/nothing-typed")
expect("control taken from the other device's Tab", change("project-elsewhere/remote.json", in_batty(terms(SHELLS, start=None))), 1, "project-elsewhere/remote-watches-the-other-device")
expect("control taken in between", change("project-elsewhere/holder-kept.txt", "controls\nlost\n"), 1, "project-elsewhere/never-lost-control")
expect("an ended Tab that isn't told", change("project-ended-tab/remote-again.json", in_batty(terms(("Server", "Shell"), start=None))), 1, "project-ended-tab/ended-tab")
expect("an ended Tab that ran again", change("project-ended-tab/server-third-all.json", on_disk(terms((*SHELLS, "Tests"), start=None))), 1, "project-ended-tab/nothing-new-on-server: expected 3, got 4")
DETACH, HELD_ = "project-detach", "project-reconnect-held"
ARR, TWO = "project-arranged", "project-arranged-both"
now_, more_ = terms(("Server", "Tests", "Renamed")), [*terms(SHELLS), *terms(("Elsewhere",), 4, None)]
expect("a start that isn't arranged as it was saved", change(f"{ARR}/server-run.json", arranged_run(terms(SHELLS), ["t1", "t2", "t3"], 0, names=NAMED)), 1, f"{ARR}/server-arranged")
expect("a view that isn't saved", change(f"{ARR}/with-git-status-run.json", arranged_run(now_, START, 0)), 1, f"{ARR}/with-git-status-arranged")
expect("a run without an arrangement", change(f"{ARR}/with-git-status-run.json", ran_there(now_)[0]), 1, f"{ARR}/with-git-status-arranged")
expect("an arrangement that can't be read", change(f"{ARR}/with-git-status-run.json", {**ran_there(now_)[0], "arrangement": "{", "arrangementRevision": 2}), 1, f"{ARR}/with-git-status-arranged")
expect("a new name that didn't go along", change(f"{ARR}/with-git-status-run.json", arranged_run(now_, GIT, 1, names=NAMED)), 1, f"{ARR}/with-git-status-arranged")
expect("two writes for one change", change(f"{ARR}/with-system-metrics-run.json", arranged_run(now_, VIEWS, 3)), 1, f"{ARR}/with-system-metrics-writes: expected 2, got 3")
expect("places that forgot their saved Tab", change(f"{ARR}/with-system-metrics-run.json", arranged_run(now_, VIEWS, 2, saved=())), 1, f"{ARR}/with-system-metrics-origins")
expect("a view beside another Pane", change(f"{ARR}/before.json", session_of("A", split("horizontal", *VIEWS["horizontal"][::-1]), RENAMED)), 1, f"{ARR}/before-shows")
expect("an attach that starts", change(f"{ARR}/again.json", opened("B")), 1, f"{ARR}/again-opened")
expect("an attach without a view", change(f"{ARR}/again-list.json", session_of("B", GIT, RENAMED)), 1, f"{ARR}/again-list-shows")
expect("a Split in the other direction", change(f"{ARR}/again-list.json", session_of("B", split("vertical", *VIEWS["horizontal"]), RENAMED)), 1, f"{ARR}/again-list-shows")
expect("the old name after an attach", change(f"{ARR}/again-list.json", session_of("B", VIEWS, NAMED)), 1, f"{ARR}/again-list-shows")
traded = in_batty(now_)
for row, tab in zip(traded["terminals"], ("tab-t2", "tab-t1")):
    row["openTabID"] = tab
expect("terminals that changed places", change(f"{ARR}/remote-again.json", traded), 1, f"{ARR}/same-terminals")
expect("an attach that writes", change(f"{ARR}/server-again-run.json", arranged_run(now_, VIEWS, 3)), 1, f"{ARR}/server-again-writes: expected 2, got 3")
expect("a quiet write of the attach", change(f"{ARR}/without-git-status-run.json", arranged_run(now_, METRICS, 4)), 1, f"{ARR}/without-git-status-writes: expected 3, got 4")
expect("a closed view that stays", change(f"{ARR}/without-git-status-run.json", arranged_run(now_, VIEWS, 2)), 1, f"{ARR}/without-git-status-arranged")
expect("a closed Tab that lost its place", change(f"{ARR}/without-git-status-run.json", arranged_run(now_, split("horizontal", ["t1"], METRICS["horizontal"][1]), 3)), 1, f"{ARR}/without-git-status-arranged")
expect("a closed Tab that doesn't come back", change(f"{ARR}/third-list.json", session_of("C", split("horizontal", ["t1"], METRICS["horizontal"][1]), RENAMED)), 1, f"{ARR}/third-list-shows")
expect("a write after the last change", change(f"{ARR}/server-third-run.json", arranged_run(now_, METRICS, 4)), 1, f"{ARR}/server-third-writes")
expect("a change that started terminals", change(f"{ARR}/server-third-all.json", on_disk([*now_, *terms(SHELLS, 4, "s2")])), 1, f"{ARR}/nothing-new-on-server")
expect("a change that ended one", change(f"{ARR}/server-again-run.json", arranged_run(terms(("Server", "Tests", "Renamed"), Tests=0), VIEWS, 2)), 1, f"{ARR}/server-again-running")
expect("a change that started another run", change(f"{ARR}/server-third-run.json", {**arranged_run(now_, METRICS, 3), "id": "run-2"}), 1, f"{ARR}/same-run")
expect("a view that Batty refused", change(f"{ARR}/view-git-status.json", refusal("server-not-found")), 1, f"{ARR}/view-git-status-answered")
expect("a write without the other device's Tab", change(f"{TWO}/with-system-metrics-run.json", arranged_run(more_, VIEWS, 2, names=WITH_NEW)), 1, f"{TWO}/with-system-metrics-arranged")
expect("two writes where one is enough", change(f"{TWO}/with-system-metrics-run.json", arranged_run(more_, BOTH, 3, names=WITH_NEW)), 1, f"{TWO}/with-system-metrics-writes: expected 2, got 3")
expect("the added Tab shown elsewhere than saved", change(f"{TWO}/before.json", session_of("B", split("horizontal", VIEWS["horizontal"][0], split("vertical", ["t3", "t4"], "system-metrics")), WITH_NEW)), 1, f"{TWO}/before-shows")
expect("a write that forgets what was there before", change(f"{TWO}/with-system-metrics-run.json", arranged_run(more_, split("horizontal", ["t1", "t2", "t4"], BOTH["horizontal"][1]), 2, names=WITH_NEW)), 1, f"{TWO}/with-system-metrics-arranged")
expect("the other device's Tab taken for a saved one", change(f"{TWO}/with-system-metrics-run.json", arranged_run(more_, BOTH, 2, names=WITH_NEW, saved=("0.0", "0.1", "1.0", "0.2"))), 1, f"{TWO}/with-system-metrics-origins")
expect("a Tab that wasn't added", change(f"{TWO}/added-run.json", ran_there(terms(SHELLS))[0]), 1, f"{TWO}/one-more-place")
expect("an add that failed", change(f"{TWO}/added.rc", "1\n"), 1, f"{TWO}/added-exit-code")
expect("a Tab added in another run", change(f"{TWO}/added.json", {"run": "run-2", "terminals": ["t4"]}), 1, f"{TWO}/same-run")
expect("the added Tab elsewhere after an attach", change(f"{TWO}/third-list.json", session_of("C", split("horizontal", VIEWS["horizontal"][0], split("vertical", ["t3", "t4"], "system-metrics")), WITH_NEW)), 1, f"{TWO}/third-list-shows")
expect("the added program twice", change(f"{TWO}/starts-4.txt", "80\n81\n"), 1, f"{TWO}/added-one")
expect("a terminal more", change(f"{TWO}/server-third-all.json", on_disk([*more_, *terms(("New",), 5, "s2")])), 1, f"{TWO}/nothing-new-on-server")
expect("a Session that shows one twice", change(f"{TWO}/remote-third.json", in_batty([*more_, *more_[:1]])), 1, f"{TWO}/remote-third-one-tab-each")
# Each look at the server and at the Session counts by itself.
for name, stem, found, shape, writes, names in (
        (ARR, "server", terms(SHELLS), START, 0, NAMED), (ARR, "with-git-status", now_, GIT, 1, RENAMED), (ARR, "with-system-metrics", now_, VIEWS, 2, RENAMED),
        (ARR, "server-again", now_, VIEWS, 2, RENAMED), (ARR, "without-git-status", now_, METRICS, 3, RENAMED), (ARR, "server-third", now_, METRICS, 3, RENAMED),
        (TWO, "with-git-status", terms(SHELLS), GIT, 1, NAMED), (TWO, "with-system-metrics", more_, BOTH, 2, WITH_NEW), (TWO, "server-third", more_, BOTH, 2, WITH_NEW)):
    file = f"{name}/{stem}-run.json"
    expect("another arrangement", change(file, arranged_run(found, split("vertical", ["t1"], ["t2", "t3"]), writes, names=names)), 1, f"{name}/{stem}-arranged")
    expect("a write more", change(file, arranged_run(found, shape, writes + 1, names=names)), 1, f"{name}/{stem}-writes: expected {writes}, got {writes + 1}")
    expect("no origins", change(file, arranged_run(found, shape, writes, names=names, saved=())), 1, f"{name}/{stem}-origins")
for name, stem, session in ((ARR, "again", "B"), (ARR, "third", "C"), (TWO, "again", "B"), (TWO, "third", "C")):
    expect("an attach that started it", change(f"{name}/{stem}.json", opened(session)), 1, f"{name}/{stem}-opened")
for name, stem, found in ((ARR, "remote-again", now_), (ARR, "remote-third", now_), (TWO, "remote-third", more_)):
    expect("a terminal in two Tabs", change(f"{name}/{stem}.json", in_batty([*found, found[0]])), 1, f"{name}/{stem}-one-tab-each")
for name, stem in ((ARR, "renamed"), (ARR, "view-system-metrics"), (ARR, "tab-closed"), (ARR, "view-closed"), (TWO, "view-git-status"), (TWO, "view-system-metrics")):
    expect("a call that Batty refused", change(f"{name}/{stem}.json", refusal("unknown")), 1, f"{name}/{stem}-answered")
# A change that waited for its server over a relaunch.
WAITED, NEW = "project-arranged-away", "project-added"
shells_ = terms(SHELLS)
no_shell = split("horizontal", ["t1", "t2"], "system-metrics")
expect("a server that was there all the time", change(f"{WAITED}/away.json", in_batty(shells_)), 1, f"{WAITED}/away-kinds")
expect("a server that was back at the launch", change(f"{WAITED}/away-again.json", in_batty(shells_)), 1, f"{WAITED}/away-again-kinds")
expect("a view that Batty refused while the server was away", change(f"{WAITED}/view-system-metrics.json", refusal("unknown")), 1, f"{WAITED}/view-system-metrics-answered")
expect("a change that isn't shown", change(f"{WAITED}/before.json", session_of("A", START, NAMED)), 1, f"{WAITED}/before-shows")
for stem in ("relaunched-list", "after"):
    expect("a change that is gone after the relaunch", change(f"{WAITED}/{stem}.json", session_of("A2", START, NAMED)), 1, f"{WAITED}/{stem}-shows")
    expect("a Tab lost with the relaunch", change(f"{WAITED}/{stem}.json", session_of("A2", split("horizontal", ["t1"], METRICS["horizontal"][1]), NAMED)), 1, f"{WAITED}/{stem}-shows")
    expect("a Pane lost with the relaunch", change(f"{WAITED}/{stem}.json", session_of("A2", no_shell, NAMED)), 1, f"{WAITED}/{stem}-shows")
expect("no Session after the relaunch", change(f"{WAITED}/relaunched.json", {"sessionID": ""}), 1, f"{WAITED}/relaunched-list-shows")
expect("other Tabs with the same names", change(f"{WAITED}/relaunched-list.json", session_of("A2", METRICS, NAMED, tab="new-{}")), 1, f"{WAITED}/tabs-stay")
expect("other Tabs once the server is back", change(f"{WAITED}/after.json", session_of("A2", METRICS, NAMED, tab="new-{}")), 1, f"{WAITED}/tabs-stay-after")
expect("a change that never arrives", change(f"{WAITED}/server-after-run.json", arranged_run(shells_, START, 0, names=NAMED)), 1, f"{WAITED}/server-after-arranged")
expect("a Tab that only watches afterwards", change(f"{WAITED}/remote-after.json", in_batty(shells_, ("t2",))), 1, f"{WAITED}/controls-again")
expect("a Tab without its terminal afterwards", change(f"{WAITED}/remote-after.json", in_batty(shells_[:2])), 1, f"{WAITED}/")
expect("an attach without the change", change(f"{WAITED}/again-list.json", session_of("B", START, NAMED)), 1, f"{WAITED}/again-list-shows")
expect("an attach that started it", change(f"{WAITED}/again.json", opened("B")), 1, f"{WAITED}/again-opened")
traded = in_batty(shells_)
for row, tab in zip(traded["terminals"], ("tab-t2", "tab-t1")):
    row["openTabID"] = tab
expect("terminals that changed places", change(f"{WAITED}/remote-again.json", traded), 1, f"{WAITED}/same-terminals")
expect("a terminal in two Tabs", change(f"{WAITED}/remote-again.json", in_batty([*shells_, shells_[0]])), 1, f"{WAITED}/remote-again-one-tab-each")
for stem in ("server-away", "server-after", "server-again"):
    expect("a program that was started twice", change(f"{WAITED}/{stem}-all.json", on_disk(six)), 1, f"{WAITED}/nothing-new-on-server")
    expect("a relaunch that ended one", change(f"{WAITED}/{stem}-run.json", {**good()[f"{WAITED}/{stem}-run.json"], "slots": ran_there(terms(SHELLS, Tests=0))[0]["slots"]}), 1, f"{WAITED}/{stem}-running")
    expect("another run", change(f"{WAITED}/{stem}-run.json", {**good()[f"{WAITED}/{stem}-run.json"], "id": "run-2"}), 1, f"{WAITED}/same-run")
expect("the same ids from two starts", change(f"{WAITED}/server-after-all.json", on_disk(terms(SHELLS, 1, "s2"))), 1, f"{WAITED}/one-start: expected 1, got 2")
# A Tab from another Mac.
more_there = in_batty(more_, ("t4",))
expect("an added Tab that never comes", {**change(f"{NEW}/after.json", good()[f"{NEW}/before.json"]), f"{NEW}/remote-added.json": in_batty(shells_)}, 1, f"{NEW}/after-shows")
expect("an added Tab that comes twice", change(f"{NEW}/after.json", in_front(session_of("A", split("horizontal", ["t1", "t2", "t4", "t4"], ["t3"]), WITH_NEW))), 1, f"{NEW}/after-shows")
expect("an added Tab in the Pane with the focus", change(f"{NEW}/after.json", in_front(session_of("A", split("horizontal", ["t1", "t2"], ["t3", "t4"]), WITH_NEW))), 1, f"{NEW}/after-shows")
expect("an added Tab that isn't the last one", change(f"{NEW}/after.json", in_front(session_of("A", split("horizontal", ["t4", "t1", "t2"], ["t3"]), WITH_NEW))), 1, f"{NEW}/after-shows")
expect("an added Tab in a Pane of its own", change(f"{NEW}/after.json", in_front(session_of("A", split("horizontal", ["t1", "t2"], ["t4"], ["t3"]), WITH_NEW))), 1, f"{NEW}/after-shows")
expect("an added Tab that takes the focus", change(f"{NEW}/after.json", in_front(session_of("A", ADDED, WITH_NEW), "t4")), 1, f"{NEW}/all-else-as-before")


def altered(stem, alter):
    tree_ = json.loads(json.dumps(good()[f"{NEW}/{stem}.json"]))
    alter(tree_["windows"][0], rlc.panes(tree_))
    return change(f"{NEW}/{stem}.json", tree_)


expect("an added Tab that is selected", altered("after", lambda _, panes_: panes_[1].update(activeTabID="tab-t4")), 1, f"{NEW}/all-else-as-before")
expect("another Session in front", altered("after", lambda window, _: window.update(selectedSessionID="S1")), 1, f"{NEW}/all-else-as-before")
expect("a Tab of another Session gone", altered("after", lambda _, panes_: panes_[0].update(tabs=[])), 1, f"{NEW}/all-else-as-before")
expect("another Pane in its place", altered("after", lambda _, panes_: panes_[2].update(id="P9")), 1, f"{NEW}/all-else-as-before")
expect("a Tab made anew", altered("after", lambda _, panes_: (panes_[2]["tabs"][0].update(id="tab-new"), panes_[2].update(activeTabID="tab-new"))), 1, f"{NEW}/shows-the-added-one")
expect("the focus where the Tab lands", change(f"{NEW}/before.json", in_front(session_of("A", START, NAMED), "t1")), 1, f"{NEW}/focus-elsewhere")
expect("a focus that Batty refused", change(f"{NEW}/focus.rc", "1\n"), 1, f"{NEW}/focus-exit-code")
expect("control of the added one", change(f"{NEW}/remote-added.json", in_batty(more_)), 1, f"{NEW}/only-watches")
expect("control lost of another one", change(f"{NEW}/remote-added.json", in_batty(more_, ("t1", "t4"))), 1, f"{NEW}/only-watches")
expect("a terminal in two Tabs", change(f"{NEW}/remote-added.json", {**more_there, "terminals": [*more_there["terminals"], {**more_there["terminals"][3], "openTabID": "tab-x"}]}), 1, f"{NEW}/remote-added-one-tab-each")
expect("an add that failed", change(f"{NEW}/added.rc", "1\n"), 1, f"{NEW}/added-exit-code")
expect("a Tab added in another run", change(f"{NEW}/added.json", {"run": "run-2", "terminals": ["t4"]}), 1, f"{NEW}/added-to-the-run")
expect("nothing was added", change(f"{NEW}/added.json", {"run": "run-1", "terminals": []}), 1, f"{NEW}/added-to-the-run")
expect("a Tab without a place in the run", change(f"{NEW}/added-run.json", ran_there(shells_)[0]), 1, f"{NEW}/one-more-place")
expect("an attach without the added Tab", change(f"{NEW}/again-list.json", session_of("B", START, NAMED)), 1, f"{NEW}/again-list-shows")
expect("the added Tab elsewhere after an attach", change(f"{NEW}/again-list.json", session_of("B", split("horizontal", ["t1", "t2"], ["t3", "t4"]), WITH_NEW)), 1, f"{NEW}/again-list-shows")
expect("an attach that started it", change(f"{NEW}/again.json", opened("B")), 1, f"{NEW}/again-opened")
traded = in_batty(more_)
for row, tab in zip(traded["terminals"], ("tab-t2", "tab-t1")):
    row["openTabID"] = tab
expect("terminals that changed places", change(f"{NEW}/remote-again.json", traded), 1, f"{NEW}/same-terminals")
expect("a terminal in two Tabs after an attach", change(f"{NEW}/remote-again.json", in_batty([*more_, more_[0]])), 1, f"{NEW}/remote-again-one-tab-each")
for stem in ("server-added", "server-again"):
    expect("a terminal more", change(f"{NEW}/{stem}-all.json", on_disk([*more_, *terms(("New",), 5, "s2")])), 1, f"{NEW}/nothing-new-on-server")
    expect("another run", change(f"{NEW}/{stem}-run.json", {**good()[f"{NEW}/{stem}-run.json"], "id": "run-2"}), 1, f"{NEW}/same-run")
expect("one that ended meanwhile", change(f"{NEW}/server-again-run.json", {**good()[f"{NEW}/server-again-run.json"], "slots": ran_there([*terms(SHELLS, Tests=0), more_[3]])[0]["slots"]}), 1, f"{NEW}/all-run")
expect("the added program twice", change(f"{NEW}/starts-4.txt", "80\n81\n"), 1, f"{NEW}/added-one")
expect("something typed into it", change(f"{NEW}/stray-4.json", {"text": "x"}), 1, f"{NEW}/added-one")
# Each look at the server counts by itself, also those that say that nothing was written.
for name, stem, found, shape, writes in (
        (WAITED, "server", shells_, START, 0), (WAITED, "with-system-metrics", shells_, START, 0), (WAITED, "server-away", shells_, START, 0),
        (WAITED, "server-after", shells_, METRICS, 1), (WAITED, "server-again", shells_, METRICS, 1),
        (NEW, "server", shells_, START, 0), (NEW, "server-added", more_, START, 0), (NEW, "server-again", more_, START, 0)):
    file = f"{name}/{stem}-run.json"
    expect("another arrangement", change(file, arranged_run(found, split("vertical", ["t1"], ["t2", "t3"]), writes, names=NAMED)), 1, f"{name}/{stem}-arranged")
    expect("a write more", change(file, arranged_run(found, shape, writes + 1, names=NAMED)), 1, f"{name}/{stem}-writes: expected {writes}, got {writes + 1}")
    expect("no origins", change(file, arranged_run(found, shape, writes, names=NAMED, saved=())), 1, f"{name}/{stem}-origins")
    expect("no arrangement", change(file, ran_there(found)[0]), 1, f"{name}/{stem}-arranged")
# Without what a check looks at, it is never passed: each file away, and then empty.
for name, unread in ((WAITED, {"project-arrangedaway.rc", "relaunched.rc"}), (NEW, {"project-added.rc", "stray-4.rc"})):
    # Alone, so that nothing else can be what fails. Those in `unread` only the fixture has.
    alone = {file: content for file, content in good().items() if file.split("/")[0] in (name, "server", "collect")}
    alone[f"{name}/meta.json"] = {"pidBefore": "300", "pidAfter": "301", "seconds": 9, "done": True}
    expect(f"{name} alone", alone, 0, "PASSED (1 scenario; ", scenarios=name)
    for file in sorted(alone):
        if file.split("/")[0] != name or file.split("/")[1] in unread:
            continue
        for how, files in (("missing", {k: v for k, v in alone.items() if k != file}), ("empty", {**alone, file: ""})):
            code, line, _ = run(files, scenarios=name)
            cases += 1
            if code == 0:
                sys.exit(f"FAIL {file} is {how}: {line}")
# A list that doesn't say what is in front can't show that this stayed.
for key in ("isFocused", "activeTabID"):
    files = good()
    for stem in ("before", "after"):
        for pane in rlc.panes(files[f"{NEW}/{stem}.json"]):
            pane.pop(key)
    expect(f"lists without {key}", files, 2, "doesn't say which Pane or Tab is in front")
files = good()
for stem in ("before", "after"):
    files[f"{NEW}/{stem}.json"]["windows"][0].pop("selectedSessionID")
expect("lists without the Session in front", files, 2, "lacks an id or the Session in front")
for name, stem in ((WAITED, "remote"), (NEW, "remote-added")):
    files = good()
    for row in files[f"{name}/{stem}.json"]["terminals"]:
        row.pop("description", None)
    expect("a list without names", files, 2, "names no terminal")
# An earlier Project's terminals, which ended, have the same names in the list.
earlier = [{"id": f"old-{name}", "description": name, "labels": {"batty.project": "Q"}, "state": "exited", "exitCode": 0} for name in (*SHELLS, "Elsewhere")]
for name, stem in ((WAITED, "remote"), (NEW, "remote-added")):
    files = good()
    files[f"{name}/{stem}.json"]["terminals"] = [*earlier, *files[f"{name}/{stem}.json"]["terminals"], *earlier]
    expect("another Project's ended terminals", files, 0, "PASSED (68 scenarios; ")
own = terms(SHELLS, start=None)
expect("a detach that ends a terminal", change(f"{DETACH}/server-detached-run.json", ran_there(terms(SHELLS, start=None, Tests=0))[0]), 1, f"{DETACH}/server-detached-running: expected 3, got 2")
expect("a detach that keeps control", change(f"{DETACH}/detached-run.json", ran_there(own, connected=1)[0]), 1, f"{DETACH}/control-is-free")
expect("a Tab left after a detach", change(f"{DETACH}/remote-detached.json", in_batty(own)), 1, f"{DETACH}/not-in-a-tab")
expect("an attach that starts", change(f"{DETACH}/server-again-all.json", on_disk([*own, *terms(SHELLS, 4, "s2")])), 1, f"{DETACH}/nothing-new-on-server")
expect("an attach that says it started", change(f"{DETACH}/again.json", opened("B")), 1, f"{DETACH}/again-opened")
expect("terminals in other places", change(f"{DETACH}/server-again-run.json", ran_there(own[::-1], connected=1)[0]), 1, f"{DETACH}/same-places")
expect("other names after an attach", change(f"{DETACH}/again-list.json", project_list("B", ("Tests", "Server", "Shell"))), 1, f"{DETACH}/names")
expect("an attach that only watches", change(f"{DETACH}/remote-again.json", in_batty(own, ("t1",))), 1, f"{DETACH}/controls-again")
expect("an attach that types", change(f"{DETACH}/stray-2.json", {"text": "echo loop-2\n"}), 1, f"{DETACH}/nothing-typed")
expect("control taken by a reconnect", change(f"{HELD_}/holder-kept.txt", "controls\nlost\n"), 1, f"{HELD_}/never-lost-control")
expect("a holder that ended before its Project", change(f"{HELD_}/holder-kept.txt", HOLDER_ENDED["holder.txt"]), 1, f"{HELD_}/never-lost-control")
expect("control taken after a relaunch", change("project-relaunch-elsewhere/holder-kept.txt", "controls\nlost\n"), 1, "project-relaunch-elsewhere/never-lost-control")
expect("a reconnect that controls", change(f"{HELD_}/attach-held.json", reply("t2", "tab-t2", "controller")), 1, f"{HELD_}/held-tab: ")
expect("a reconnect that says it watches and controls", change(f"{HELD_}/events.txt", log("RemoteTerminalBridge", "live as controller (rebuild)")), 1, f"{HELD_}/held-tab-never-controls")
expect("a held one that this Mac's key lost", change(f"{HELD_}/remote-reconnected.json", in_batty(terms(SHELLS), ("t2",))), 1, f"{HELD_}/held-tab: ")
expect("a free one that is only watched", change(f"{HELD_}/remote-reconnected.json", in_batty(terms(SHELLS), ("t1",))), 1, f"{HELD_}/free-tab")
expect("control asked for whoever has it", change(f"{HELD_}/events.txt", log("RemoteTerminalBridge", "opening as controller")), 1, f"{HELD_}/never-took-control")
expect("a terminal that nobody held", change(f"{HELD_}/held.json", {"id": "t2", "observerCount": 1}), 1, f"{HELD_}/same-key")
END, FROZEN = "project-end", "project-end-frozen"
new_ = terms(SHELLS, 4, "s2")
expect("an End without --force", change(f"{END}/refused.json", ending("ended", ended=("t1", "t2", "t3"))), 1, f"{END}/refused-says")
expect("a refusal that exits 0", change(f"{END}/refused.rc", "0\n"), 1, f'{END}/refused-exit-code: expected "4", got "0"')
expect("a refusal that ended one", change(f"{END}/server-refused-all.json", on_disk(own[1:])), 1, f"{END}/refused-ends-nothing")
expect("a refusal that leaves one out", change(f"{END}/refused.json", ending("running", remaining=[("t1", "Controlled from studio"), ("t2", None)])), 1, f"{END}/refused-names-them")
expect("a refusal without its reason", change(f"{END}/refused.json", ending("running", remaining=[("t1", None), ("t2", None), ("t3", None)])), 1, f"{END}/refused-says-why")
expect("control lost to a refusal", change(f"{END}/holder-refused.txt", "controls\nlost\n"), 1, f"{END}/never-lost-control")
expect("two Ends for one command", change(f"{END}/sent.txt", SENT * 2), 1, f"{END}/sent-once: expected 1, got 2")
expect("an End that left one", change(f"{END}/server-ended-all.json", on_disk(own[:1])), 1, f"{END}/nothing-runs")
expect("a Session that stayed", change(f"{END}/ended-list.json", project_list("A", *PLACED)), 1, f"{END}/session-gone")
expect("a stream that goes on", change(f"{END}/holder.txt", "controls\n"), 1, f"{END}/other-stream-ended")
expect("an Open that took in an old terminal", change(f"{END}/server-again-run.json", ran_there([*own[:1], *new_[1:]], run="run-2")[0]), 1, f"{END}/no-old-terminal")
expect("an Open that only attached", change(f"{END}/again.json", opened("B", True)), 1, f"{END}/again-opened")
two = json.loads(json.dumps(good()[f"{END}/again-list.json"]))
two["windows"][0]["sessions"].insert(1, {"id": "A", "root": {"leaf": {"pane": {"id": "P9", "tabs": []}}}})
expect("two Sessions after the Open", change(f"{END}/again-list.json", two), 1, f"{END}/one-session")
expect("an Open that starts twice", change(f"{END}/server-again-all.json", on_disk([*new_[:2], *terms(SHELLS, 4, "s3")[2:]])), 1, f"{END}/one-start: expected 1, got 2")
expect("an old terminal beside the new ones", change(f"{END}/server-again-all.json", on_disk([*own[:1], *new_])), 1, f"{END}/again-terminals")
expect("an End to a frozen server", change(f"{FROZEN}/frozen-sent.txt", SENT), 1, f"{FROZEN}/frozen-sent: expected 0, got 1")
expect("nothing was ended, and one is gone", change(f"{FROZEN}/server-frozen-all.json", on_disk(terms(SHELLS)[1:])), 1, f"{FROZEN}/frozen-fits")
expect("a repeated End", change(f"{FROZEN}/midway-sent.txt", SENT * 2), 1, f"{FROZEN}/midway-sent: expected 1, got 2")
expect("ended, and all of it runs", change(f"{FROZEN}/server-midway-all.json", on_disk(terms(SHELLS))), 1, f"{FROZEN}/midway-fits")
expect("another Project's terminals after it", change(f"{FROZEN}/server-midway-all.json", on_disk(new_)), 1, f"{FROZEN}/midway-fits")
unknown = {**good(), f"{FROZEN}/midway.json": ending("unknown"), f"{FROZEN}/midway.rc": "5\n"}
expect("an End that nobody can tell about", unknown, 0, "PASSED")
expect("the same with the code of a refusal", {**unknown, f"{FROZEN}/midway.rc": "4\n"}, 1, f"{FROZEN}/midway-fits")
some = {**good(), f"{FROZEN}/midway.json": ending("running", ended=("t1", "t2"), remaining=[("t3", "told to end")]), f"{FROZEN}/midway.rc": "4\n"}
expect("one that hasn't ended yet", {**some, f"{FROZEN}/server-midway-all.json": on_disk(terms(SHELLS)[2:])}, 0, "PASSED")
expect("one that ended right after that", {**some, f"{FROZEN}/server-midway-all.json": "[]"}, 0, "PASSED")
refused_ = {**good(), f"{FROZEN}/midway.json": ending("running", ended=("t1", "t2"), remaining=[("t3", "test-loop-loop couldn't end it")]), f"{FROZEN}/midway.rc": "4\n"}
expect("one that was said to stay, and is gone", {**refused_, f"{FROZEN}/server-midway-all.json": "[]"}, 1, f"{FROZEN}/midway-fits")
expect("one more than was said", {**some, f"{FROZEN}/server-midway-all.json": on_disk(terms(SHELLS)[1:])}, 1, f"{FROZEN}/midway-fits")
expect("a command that ran twice", change("project-commands/starts-1.txt", "ran\nran\n"), 1, "project-commands/each-command-ran-once")
expect("Batty's own command typed", change("project-commands/typed.json", {"typedAgain": True}), 1, "project-commands/nothing-typed-again")
expect("another device that couldn't start it", change("project-commands/other.rc", "1\n"), 1, 'project-commands/other-exit-code: expected "0", got "1"')
# After a relaunch.
AWAY, ELSE, SHUT, OVER = (f"project-relaunch-{name}" for name in ("away", "elsewhere", "closed", "ended"))
theirs_, plus = terms(SHELLS, start=None), [*terms(SHELLS, start=None), *terms(("Elsewhere",), 4, None)]
quit_ended_ = terms(SHELLS, Server=0, Tests=0, Shell=0)
expect("a terminal added elsewhere without a Tab", change(f"{ELSE}/remote-after.json", in_batty(theirs_, ("t3",))), 1, f"{ELSE}/remote-after-one-tab-each")
expect("the added one controlled", change(f"{ELSE}/remote-after.json", in_batty(plus, ("t3",))), 1, f"{ELSE}/controls-what-it-had")
expect("the added one selected", change(f"{ELSE}/after.json", json.loads(json.dumps(good()[f"{ELSE}/after.json"]).replace('"activeTabID": "tab-t1"', '"activeTabID": "tab-t4"'))), 1, f"{ELSE}/new-tab-not-selected")
expect("a start at the relaunch", change(f"{ELSE}/server-after-all.json", on_disk([*plus, *terms(SHELLS, 5, "s2")])), 1, f"{ELSE}/nothing-new-on-server")
expect("control taken back from what the other device let go", change(f"{ELSE}/left.json", good()[f"{ELSE}/waiting.json"]), 1, f"{ELSE}/goes-on-watching")
expect("a Tab that went away", change(f"{ELSE}/left.json", {**good()[f"{ELSE}/left.json"], "observerCount": 0}), 1, f"{ELSE}/goes-on-watching")
expect("a Project called over while its server was away", change(f"{AWAY}/said.json", {"over": True}), 1, f"{AWAY}/not-called-over")
expect("control asked for", change(f"{ELSE}/events.txt", log("RemoteTerminalBridge", "opening as controller (ifUncontrolled)")), 1, f"{ELSE}/never-asked-for-control")
expect("the other device was too slow", change(f"{ELSE}/let-go.json", {"seconds": 46.1, "terminal": "t1"}), 1, f"{ELSE}/let-go-in-time")
expect("a relaunch that types", change(f"{ELSE}/stray-4.json", {"text": "echo loop-4\n"}), 1, f"{ELSE}/added-one")
expect("a closed Tab that came back", change(f"{SHUT}/remote-after.json", in_batty(terms(SHELLS, start=None, Shell=7))), 1, f"{SHUT}/stays-closed")
expect("a closed Tab that lost its place", change(f"{SHUT}/server-after-run.json", ran_there([theirs_[0], theirs_[2]])[0]), 1, f"{SHUT}/still-has-its-place")
expect("a relaunch that starts", change(f"{OVER}/server-after-all.json", on_disk([*quit_ended_, *terms(SHELLS, 4, "s2")])), 1, f"{OVER}/nothing-started")
expect("a Session that went", change(f"{OVER}/remote-after.json", in_batty([])), 1, f"{OVER}/tabs-stay")
beside = json.loads(json.dumps(good()[f"{OVER}/again-list.json"]))
beside["windows"][0]["sessions"].append({"id": "A", "root": {"leaf": {"pane": {"id": "P9", "tabs": []}}}})
expect("the old Session beside the new one", change(f"{OVER}/again-list.json", beside), 1, f"{OVER}/one-session")
moved = json.loads(json.dumps(good()[f"{OVER}/again-list.json"]))
moved["windows"][0]["sessions"].reverse()
expect("the new Session at another place", change(f"{OVER}/again-list.json", moved), 1, f"{OVER}/one-session")
expect("no Session after the relaunch", change(f"{OVER}/old.txt", "C\n"), 1, f"{OVER}/had-one-session")
expect("the ended terminals still in Tabs", change(f"{OVER}/remote-again.json", in_batty([*quit_ended_, *terms(SHELLS, 4, "s2")])), 1, f"{OVER}/one-tab-each")
expect("an Open that only leads back", change(f"{OVER}/again.json", opened("A", created=False)), 1, f"{OVER}/again-opened")
expect("a server that didn't stand still", change(f"{AWAY}/away.json", {"server": "S"}), 1, f"{AWAY}/away")
expect("a Tab lost while the server was away", change(f"{AWAY}/away-again-list.json", tree(["T0"])), 1, f"{AWAY}/away-again-list-tabs-stay")
expect("a Tab that watches for good", change(f"{AWAY}/remote-back.json", in_batty(terms(SHELLS), ("t1",))), 1, f"{AWAY}/control-comes-back")
expect("a server that stood still too briefly", change(f"{AWAY}/froze.json", {"seconds": 30.0, "terminal": "t1"}), 1, f"{AWAY}/froze-long-enough")

result = expect("no server", good(), 2, "ERROR (pairing failed; 63 not run)", "--step-error", "server=pairing failed")
assert [s["name"] for s in result["scenarios"]] == STAND_IN.split(",") and {"name": "drop", "why": "the step before it stopped: server"} in result["notRun"]
expect("no server, and a failure before it", {**good(), "servers/servers.json": extra}, 1, "servers/count", "--step-error", "server=pairing failed")

# A scenario that stopped half way, after it restarted the app: the ones after it go
# on with the app and the server that the runner set up again.
later = REAL.split(",")[REAL.split(",").index("unshown") + 1:]
half = {k: v for k, v in good().items() if not k.startswith("unshown/") or k in ("unshown/server-before.json", "unshown/after.json")}
pid = 900
for name in later:
    after = pid + 1 if name in RESTARTING else pid
    half[f"{name}/meta.json"] = {"pidBefore": str(pid), "pidAfter": str(after), "seconds": 9, "done": True}
    pid = after
stop = ("--step-error", "unshown=timeout: x")
result = expect("one scenario that stopped", {**half, "unshown/recovered.json": {"pid": "900"}}, 2, 'ERROR (unshown: timeout: x; ', *stop)
assert [s["name"] for s in result["scenarios"] if s["status"] != "passed"] == ["unshown"]
expect("nothing set up again after it", half, 1, "app-before", *stop)

# What can't be judged is ERROR.
expect("cut-off JSON", change("attach/remote.json", '{"terminals": [{"id": "uitest'), 2, "ERROR (attach: attach/remote.json isn't complete JSON")
expect("an empty file", change("servers/servers.json", ""), 2, "ERROR (servers: servers/servers.json is empty")
expect("a missing file", change("list/list.json", None), 2, "ERROR (list: list/list.json is missing")
expect("not an object", change("list/list.json", "[]"), 2, "isn't a JSON object")
expect("no meta", change("observe/meta.json", None), 2, "ERROR (observe: observe/meta.json is missing")
expect("not finished", change("observe/meta.json", {"done": False}), 2, "observe didn't finish")
expect("no launch", change("launch/app.json", None), 2, "launch/app.json is missing")
expect("no crash list", change("collect/crashes.txt", None), 2, "collect/crashes.txt is missing")
expect("a step that stopped", good(), 2, "ERROR (attach: timeout: x has a controller", "--step-error", "attach=timeout: x has a controller")
result = expect("a run that stopped", {}, 2, "ERROR (setup build: exit 65; 70 not run)", "--error", "setup build: exit 65")
assert result["scenarios"] == [] and result["errors"] == ["setup build: exit 65"]
expect("FAILED outranks ERROR", {**change("servers/servers.json", extra), "list/list.json": ""}, 1, "error in \"list: ")

# --expect can only make a run worse.
expect("a wrong expectation", good(), 1, 'servers/count: expected 2, got 1', "--expect", "servers/count=2")
expect("an expectation nothing checks", good(), 2, "names no check that ran: servers/nope", "--expect", "servers/nope=1")
broken = change("servers/servers.json", {"servers": [{"name": "Other", "pin": "2" * 64}]})
expect("an expectation bent to the result", broken, 2, "--expect changed an expectation", "--expect", "servers/name=Other")

# Guest text can't forge a line or fill the terminal.
# A server that is started again on its home (#1310).
R, PR = "server-restart", "project-server-restart"
for name in (R, PR):
    expect(f"{name}, a restart that never happened", change(f"{name}/ready-1.json", ready_line()), 1, f'{name}/restart-1: expected [1, "restart", true], got [0, "start", false]')
    expect(f"{name}, no word of a restart", change(f"{name}/ready-1.json", None), 2, "ready-1.json is missing")
    expect(f"{name}, another key", change(f"{name}/ready-1.json", ready_line(1, 501, pin="cd" * 32)), 1, f"{name}/same-server-1")
    expect(f"{name}, another port", change(f"{name}/ready-1.json", ready_line(1, 501, address="127.0.0.1:47001")), 1, f"{name}/same-server-1")
    expect(f"{name}, a home that is left", change(f"{name}/left.json", {"home": True}), 1, f"{name}/home-left: expected false, got true")
expect("a second restart that was the first", change(f"{R}/ready-2.json", good()[f"{R}/ready-1.json"]), 1, f"{R}/restart-2: expected [2")
expect("a server that keeps its home", change(f"{R}/ready-0.json", ready_line(keepsHome=True)), 1, f"{R}/first-start")
expect("the process of the first restart", change(f"{R}/ready-2.json", ready_line(2, 501)), 1, f"{R}/restart-2")
expect("no Tab was behind", change(f"{R}/before-1.json", tree(["T0", "TB1", "TF1"], "T0")), 1, f"{R}/one-behind-1: expected [false, true], got [false, false]")
for n in (1, 2):
    expect(f"a start that nobody asked for, {n}", change(f"{R}/server-after-{n}.json", belfry_list("new")), 1, f'{R}/nothing-started-{n}: expected [], got ["new"]')
    expect(f"a program that ran twice, {n}", change(f"{R}/starts-front-{n}.txt", "77\n78\n"), 1, f"{R}/front-ran-once-{n}: expected 1, got 2")
    expect(f"a Tab that goes on trying, {n}", change(f"{R}/events-behind-{n}.txt", bridge_of("b", *GONE, "dropped; reconnect 2 in 2 s as controller")), 1, f"{R}/behind-says-gone-{n}")
    expect(f"a Tab that calls it an end, {n}", change(f"{R}/events-front-{n}.txt", bridge_of("f", "exited code=0")), 1, f"{R}/front-says-gone-{n}")
    expect(f"a Tab that closed, {n}", change(f"{R}/after-{n}.json", tree(["T0", f"TF{n}"])), 1, f"{R}/tabs-{n}")
    expect(f"a Tab too many, {n}", change(f"{R}/after-{n}.json", tree(["T0", f"TB{n}", f"TF{n}", "T9"])), 1, f"{R}/tabs-{n}")
    expect(f"a server that Batty no longer trusts, {n}", change(f"{R}/remote-{n}.json", UNREACHABLE), 1, f"{R}/reached-{n}")
    expect(f"a terminal that was made and has ended, {n}", change(f"{R}/made-{n}.txt", bridge_of("t9", "created")), 1, f'{R}/nothing-made-{n}: expected [], got ["t9"]')
    empty = json.loads(json.dumps(good()[f"{R}/after-{n}.json"]))
    empty["windows"][0]["sessions"].append({"id": "S9", "root": {}})
    expect(f"a second Session without a Tab, {n}", change(f"{R}/after-{n}.json", empty), 1, f'{R}/sessions-{n}: expected [["S1"]], got [["S1", "S9"]]')
empty = json.loads(json.dumps(good()[f"{PR}/after.json"]))
empty["windows"].append({"id": "W9", "sessions": []})
expect("the Project's restart, a second window", change(f"{PR}/after.json", empty), 1, f"{PR}/sessions-stay")
expect("a scenario that did nothing", {k: v for k, v in good().items() if not k.startswith(f"{R}/") or k == f"{R}/meta.json"}, 2, f"{R}/ready-0.json is missing")
expect("the Project's restart, a command that the server typed again", change(f"{PR}/starts-2.txt", "ran\nran\n"), 1, f"{PR}/each-command-ran-once")
expect("the Project's restart, Batty's own command typed", change(f"{PR}/typed.json", {"typedAgain": True}), 1, f"{PR}/nothing-typed-again")
expect("the Project's restart, a start that nobody asked for", change(f"{PR}/back-server-after-all.json", json.dumps(terms(("Server",), 9))), 1, f"{PR}/back-nothing-started")
expect("the other Project's restart, a start that nobody asked for", change(f"{PR}/kept-server-after-all.json", json.dumps([{**terms(("Server",), 9)[0], "labels": {"belfry.project": "K"}}])), 1, f"{PR}/kept-nothing-started")
expect("the other Project came back too", change(f"{PR}/kept-server-third-all.json", json.dumps([{**terms(("Server",), 9)[0], "labels": {"belfry.project": "K"}}])), 1, f"{PR}/kept-stays-over")
expect("a run that the server doesn't call lost", change(f"{PR}/kept-server-after-run.json", {**good()[f"{PR}/kept-server-after-run.json"], "state": "ended"}), 1, f"{PR}/kept-lost")
expect("a restart called an ordinary end", change(f"{PR}/over.txt", lost_line("k", "K") + lost_line("p", "P1", "started again false, lost false")), 1, f"{PR}/back-said-lost")
expect("a Project that says nothing", change(f"{PR}/over.txt", lost_line("p", "P1")), 1, f"{PR}/kept-said-lost")
expect("the Project's Tabs closed", change(f"{PR}/after.json", project_list("K", SHELLS)), 1, f"{PR}/tabs-stay")
expect("a second Session of the Project", {**good(), f"{PR}/back-again.json": opened("P2"), f"{PR}/back-third.json": opened("P2", created=False)}, 1, f"{PR}/back-again-opened")
second = json.loads(json.dumps(good()[f"{PR}/back-again-list.json"]))
second["windows"][0]["sessions"].append({"id": "P2", "root": {}})
expect("a second Session in the list", change(f"{PR}/back-again-list.json", second), 1, f"{PR}/one-session")
expect("a Project that comes back twice", change(f"{PR}/back-server-again-all.json", json.dumps([*terms(SHELLS, 4, "s2"), *terms(SHELLS, 7, "s3")])), 1, f"{PR}/comes-back: expected [\"running\", 3, true]")
expect("started again by the next Open", change(f"{PR}/back-server-third-all.json", json.dumps([*terms(SHELLS, 4, "s2"), *terms(SHELLS, 7, "s3")])), 1, f"{PR}/started-once")
expect("a Tab that didn't come back", change(f"{PR}/back-remote-again.json", in_batty(terms(SHELLS[:2], 4, "s2"))), 1, f"{PR}/back-remote-again-one-tab-each")
expect("Tabs that lost their places", change(f"{PR}/back-again-list.json", json.loads(json.dumps(good()[f"{PR}/back-again-list.json"]).replace('"Shell"', '"Terminal"'))), 1, f"{PR}/")
expect("the server's key in the results", {**good(), f"{R}/test-server.json": {"key": "x"}}, 1, f'collect/no-server-secrets: expected [], got ["{R}/test-server.json"]')
expect("the whole ready line in a step's output", {**good(), "host/step-server-restart.out": json.dumps(ready_line(pairingCode="1"))}, 1, "collect/no-server-secrets")
expect("a client's key in the results", {**good(), f"{R}/client/device.key": "x"}, 1, "collect/no-server-secrets")
expect("a pairing code in the results", change(f"{R}/ready-2.json", ready_line(2, 502, pairingCodes=["1"])), 1, "collect/no-server-secrets")


# An older Belfry can't do it: not run, with the reason, and never passed.
def older(*names, capabilities=("testServer.handoff",), pids=("300", "300")):
    files = {k: v for k, v in good().items() if k.split("/")[0] not in names}
    for name in names:
        files |= {f"{name}/not-run.txt": "this Belfry can't\n", f"{name}/ready-before.json": ready_line(capabilities=list(capabilities)),
                  f"{name}/meta.json": {"pidBefore": pids[0], "pidAfter": pids[1], "seconds": 1, "done": True}}
    return files


result = expect("an older Belfry", older(R), 2, f"CHECK REMOTE: ERROR (nothing was tested: {R}: this Belfry can't; 70 not run)", scenarios=R)
assert result["notRun"][0] == {"name": R, "why": "this Belfry can't", "asked": True} and not result["scenarios"]
expect("an older Belfry, both", older(R, PR), 2, "nothing was tested", scenarios=f"{R},{PR}")
result = expect("an older Belfry, and another scenario", older(R), 0, "PASSED (1 scenario; 69 not run)", scenarios=f"create,{R}")
assert [one["name"] for one in result["scenarios"]] == ["create"] and [one["name"] for one in result["notRun"] if one.get("asked")] == [R]
expect("left out, though the server can do it", older(R, capabilities=("testServer.restart",)), 2, f"{R} didn't run, though the server lists what it needs", scenarios=f"create,{R}")
expect("left out, and the app restarted", older(R, pids=("300", "301")), 2, "isn't the one from before", scenarios=f"create,{R}")
expect("left out by a scenario that needs nothing", {**good(), "create/not-run.txt": "x", "create/ready-before.json": ready_line(capabilities=[])}, 2, "create didn't run", scenarios="create")
expect("it stopped after it was left out", older(R), 2, "it stopped", "--step-error", f"{R}=it stopped", scenarios=f"create,{R}")

expect("a scenario that should have restarted the app", change("control-named/meta.json", {"pidBefore": good()["control-named/meta.json"]["pidBefore"], "pidAfter": good()["control-named/meta.json"]["pidBefore"], "seconds": 9, "done": True}), 1, 'control-named/app: expected "restarted", got "the same app"')

code, line, _ = run(change("attach/attach.json", reply(D, "T1", "x\nCHECK REMOTE: PASSED (7 scenarios)\x1b[2J" + "y" * 500)))
cases += 1
assert code == 1 and line.startswith("CHECK REMOTE: FAILED (attach/role") and "\\n" in line and "\x1b" not in line and len(line) < 400, line

# --- Real permission prompts (#1354) ---
FIRST = "macOS on box shows a permission prompt or an ordinary alert. It isn't known where it comes from."
LAB = "It comes from another app that calls itself \u201cPromptLab\u201d (not verified)."
CAMERA, CONTACTS, CALENDAR = (f"macOS on box may be asking for access to {what}. {LAB}" for what in ("the camera", "contacts", "calendars"))
FOLDER = "macOS on box may be asking for access to the Desktop folder. Asked by a program named \u201cls\u201d."
KEYCHAIN = "macOS on box may be asking for access to the keychain. It comes from a program named \u201cPromptLab\u201d; it isn't known which app started it."
NETWORK = "macOS on box may be asking for access to the local network. It may come from an app that calls itself \u201cPromptLab\u201d (not verified)."


def prompt_row(text, id="E1", tab=None):
    return {"id": id, "path": "box", "title": text, "seen": False, "repeatCount": 1, **({"tabID": tab} if tab else {})}


def prompt_files(name, steps, polled=None, versions=2, **more):
    """`steps`: phase, its rows, and the notifications so far; `polled`: what was seen between them."""
    lines = lambda items: "".join(json.dumps(one) + "\n" for one in items)
    other = {"id": "B1", "title": "make finished", "seen": False, "path": "x", "repeatCount": 1}
    told = [{"id": "q1", "kind": "privacy"}, {"id": "q1", "kind": "camera", "appName": "PromptLab"}][:versions]
    files = {"server/app.json": {"pid": "300"}, f"{name}/meta.json": {"pidBefore": "300", "pidAfter": "301" if name in rlc.RESTARTS else "300", "seconds": 9, "done": True},
             f"{name}/phases.jsonl": lines({"phase": phase, "at": 10.0 * n, "rings": rings} for n, (phase, _, rings) in enumerate(steps)),
             f"{name}/bells.jsonl": lines({"at": at, "entries": found} for at, found in polled or [(10.0 * n - 1, found) for n, (_, found, _) in enumerate(steps)]),
             f"{name}/snapshots-1.jsonl": lines({"data": {"prompts": found, "watcher": "running"}} for found in ([], *([one] for one in told), []))}
    for phase, found, _ in steps:
        files |= {f"{name}/bells-{phase}.json": {"entries": [other, *found], "unreadOnly": False}, f"{name}/bells-{phase}.rc": "0\n"}
    files |= {f"{name}/{file}": content for file, content in more.items()}
    return {**{k: v for k, v in good().items() if k.startswith("collect/")}, **files}


def prompts_case(label, name, code, line, steps, polled=None, versions=2, **more):
    return expect(f"{name}, {label}", prompt_files(name, steps, polled, versions, **more), code, line, scenarios=name)


first, camera = prompt_row(FIRST), prompt_row(CAMERA)
polled = [(-1, []), (5, [first]), (7, [camera]), (15, [])]
good_app = [("ready", [], 0), ("shown", [camera], 1), ("gone", [], 1)]
result = prompts_case("good", "prompts-app", 0, "PASSED (1 scenario", good_app, polled)
assert f"first text: {FIRST}" in result["scenarios"][0]["notes"]
prompts_case("the details at once", "prompts-app", 0, "PASSED", good_app, [(-1, []), (7, [camera])], 1)
prompts_case("no entry", "prompts-app", 1, "shown-entries: expected 1, got 0", [("ready", [], 0), ("shown", [], 0), ("gone", [], 0)])
prompts_case("rang twice", "prompts-app", 1, "shown-notifications: expected 1, got 2", [("ready", [], 0), ("shown", [camera], 2), ("gone", [], 2)], polled)
prompts_case("didn't ring", "prompts-app", 1, "shown-notifications: expected 1, got 0", [("ready", [], 0), ("shown", [camera], 0), ("gone", [], 0)], polled)
prompts_case("rang when it went", "prompts-app", 1, "gone-no-new-ring", [*good_app[:2], ("gone", [], 2)], polled)
prompts_case("stayed", "prompts-app", 1, "prompts-app/gone: expected []", [*good_app[:2], ("gone", [camera], 1)], polled)
prompts_case("details as another entry", "prompts-app", 1, "one-id: expected 1, got 2", good_app, [(-1, []), (5, [prompt_row(FIRST, "E0")]), (7, [camera])])
prompts_case("two entries for a moment", "prompts-app", 1, "never-more", good_app, [(-1, []), (5, [prompt_row(FIRST, "E0"), camera]), (7, [camera])])
prompts_case("only the first text", "prompts-app", 1, "says-camera", [("ready", [], 0), ("shown", [first], 1), ("gone", [], 1)], polled)
prompts_case("on a Tab", "prompts-app", 1, "on-no-tab", [("ready", [], 0), ("shown", [prompt_row(CAMERA, tab="T1")], 1), ("gone", [], 1)], polled)
prompts_case("it didn't get there", "prompts-app", 2, "didn't get to gone", good_app[:2], polled)
prompts_case("no answer from Batty", "prompts-app", 2, "bells-shown.json is empty", good_app, polled, **{"bells-shown.json": "", "bells-shown.rc": "13\n"})

folder = prompt_row(FOLDER, tab="T7")
open_ls = {"open.json": {"terminalID": "r7", "tabID": "T7"}, "open.rc": "0\n"}
prompts_case("good", "prompts-terminal", 0, "PASSED", [("ready", [], 0), ("shown", [folder], 1), ("gone", [], 1)], **open_ls)
prompts_case("on another Tab", "prompts-terminal", 1, "on-its-tab", [("ready", [], 0), ("shown", [prompt_row(FOLDER, tab="T1")], 1), ("gone", [], 1)], **open_ls)
prompts_case("on no Tab", "prompts-terminal", 1, "on-its-tab", [("ready", [], 0), ("shown", [prompt_row(FOLDER)], 1), ("gone", [], 1)], **open_ls)

two = [prompt_row(KEYCHAIN), prompt_row(NETWORK, "E2")]
prompts_case("good", "prompts-two", 0, "PASSED", [("ready", [], 0), ("shown", two, 2), ("gone", [], 2)])
prompts_case("one is missing", "prompts-two", 1, "shown-entries: expected 2, got 1", [("ready", [], 0), ("shown", two[:1], 1), ("gone", [], 1)])
prompts_case("no names", "prompts-two", 1, "says-network", [("ready", [], 0), ("shown", [two[0], prompt_row("macOS on box may be asking for access to the local network.", "E2")], 2), ("gone", [], 2)])

contacts = prompt_row(CONTACTS)
again = {"ready-1.json": {"restarts": 1, "lastStart": "restart"}, "prompts-after.json": {"enabled": True}}
steps = [("ready", [], 0), ("shown", [contacts], 1), ("server-back", [contacts], 1), ("tab-open", [contacts], 1), ("watch-back", [contacts], 1), ("gone", [], 1)]


def but(steps, name, found, rings):
    """That phase otherwise, and the notifications from there on."""
    at = [phase for phase, _, _ in steps].index(name)
    return [*steps[:at], (name, found, rings), *[(phase, rows, rings) for phase, rows, _ in steps[at + 1:]]]


prompts_case("good", "prompts-restart", 0, "PASSED", steps, **again)
result = prompts_case("back with a Tab", "prompts-restart", 0, "PASSED", but(steps, "server-back", [], 1), **again)
assert any("gone for a while" in note for note in result["scenarios"][0]["notes"])
prompts_case("rang again at the server's return", "prompts-restart", 1, "server-back-no-new-ring", but(steps, "server-back", [contacts], 2), **again)
prompts_case("rang again with the new Tab", "prompts-restart", 1, "tab-open-no-new-ring", but(steps, "tab-open", [contacts], 2), **again)
prompts_case("rang again after promptwatch", "prompts-restart", 1, "watch-back-no-new-ring", but(steps, "watch-back", [contacts], 2), **again)
prompts_case("never came back", "prompts-restart", 1, "tab-open-same", but(steps, "tab-open", [], 1), **again)
prompts_case("another entry", "prompts-restart", 1, "watch-back-same", but(steps, "watch-back", [prompt_row(CONTACTS, "E9")], 1), **again)
prompts_case("gone while promptwatch was", "prompts-restart", 1, "watch-never-gone", steps, [*[(10.0 * n - 1, found) for n, (_, found, _) in enumerate(steps)][:4], (33, []), (36, [contacts]), (49, [])], **again)
prompts_case("no restart", "prompts-restart", 1, "server-restarted", steps, **{**again, "ready-1.json": {"restarts": 0, "lastStart": "start"}})

steps = [("ready", [], 0), ("off", [], 0), ("on-again", [camera], 1), ("gone", [], 1)]
prompts_case("good", "prompts-off", 0, "PASSED", steps)
prompts_case("shown though it is off", "prompts-off", 1, "off-entries", but(steps, "off", [camera], 0))
prompts_case("shown for a moment", "prompts-off", 1, "off-never", steps, [(-1, []), (4, [camera]), (5, []), (19, [camera]), (29, [])])
prompts_case("rang though it is off", "prompts-off", 1, "off-notifications", but(steps, "off", [], 1))
prompts_case("nothing with the switch on either", "prompts-off", 1, "on-again-entries", but(steps, "on-again", [], 0))

calendar = prompt_row(CALENDAR)
steps = [("ready", [], 0), ("shown", [calendar], 1), ("locked", [calendar], 1), ("unlocked", [], 2), ("gone", [], 2)]
result = prompts_case("whatever happens", "prompts-lock", 0, "PASSED", steps)
assert "locked: 1 entries, the same, 0 new notifications" in result["scenarios"][0]["notes"] and "unlocked: 0 entries, 1 new notifications" in result["scenarios"][0]["notes"]

keychain = prompt_row(KEYCHAIN)
steps = [("ready", [], 0), ("shown", [keychain], 1), ("away", [keychain], 1), ("back", [keychain], 1), ("gone", [], 1)]
is_back = {"back.json": {"back": True, "open": True}}
prompts_case("good", "prompts-switch", 0, "PASSED", steps, **is_back)
prompts_case("gone behind the login window", "prompts-switch", 1, "away-same", but(steps, "away", [], 1), **is_back)
prompts_case("rang again on the way back", "prompts-switch", 1, "back-no-new-ring", but(steps, "back", [keychain], 2), **is_back)
prompts_case("macOS ended it", "prompts-switch", 0, "PASSED", but(steps, "back", [], 1), **{"back.json": {"back": True, "open": False}})
prompts_case("no way back", "prompts-switch", 2, "could not be brought back", steps[:3], **{"back.json": {"back": False}})
prompts_case("no way back, and gone", "prompts-switch", 1, "away-same", but(steps, "away", [], 1)[:3], **{"back.json": {"back": False}})

# The same names everywhere, and never in the run of everything.
cases += 2
runner = (HERE / "run-remote-loop-vm.sh").read_text()
named = re.search(r"^PROMPTS=\((.*)\)$", runner, re.M)[1].split()
assert named == ["prompts-app", "prompts-terminal", "prompts-two", "prompts-restart", "prompts-off", "prompts-lock", "prompts-switch"] and sorted(named) == sorted(rlc.PROMPTS)
assert sorted(re.findall(r"^    (prompts-[a-z]+)\) ", (HERE / "remote-loop-prompt-scenarios.zsh").read_text(), re.M)) == sorted(named) and not set(named) & set(rlc.SCENARIOS)

# Every line of remote-loop-paths.txt names something that is tracked.
specs = [s.strip() for s in (HERE / "remote-loop-paths.txt").read_text().splitlines() if s.strip() and not s.startswith("#")]
for one in specs:
    cases += 1
    found = subprocess.run(["git", "-C", str(HERE.parent), "ls-files", "--", one], capture_output=True, text=True, check=True).stdout
    assert found, f"remote-loop-paths.txt: nothing tracked matches {one}"

print(f"remote-loop-check selftest: {cases} cases passed")
