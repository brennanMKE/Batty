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

ALL = "servers,list,refused,attach,observe,detach,off"
D, E = "uitest-disconnected", "uitest-controlled-elsewhere"
cases = 0


def tree(tabs, active=None):
    pane = {"id": "P1", "activeTabID": active or tabs[-1], "isFocused": True, "tabs": [{"id": t, "title": "~" if t == "T0" else "uitest-remote-ready"} for t in tabs]}
    return {"pid": 1, "windows": [{"id": "W1", "selectedSessionID": "S1", "sessions": [{"id": "S1", "root": {"leaf": {"pane": pane}}}]}]}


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


HELD = {"controlled": True, "controlledHere": True, "disconnected": None}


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
    for name in ALL.split(","):
        files[f"{name}/meta.json"] = {"pidBefore": "100", "pidAfter": "200" if name == "off" else "100", "seconds": 3, "done": True}
    return files


def run(files, *args, scenarios=ALL):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        for name, content in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content if isinstance(content, str) else json.dumps(content))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = rlc.main(["--results", folder, "--out", str(root / "result.json"), "--scenarios", scenarios, *args])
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


result = expect("a good run", good(), 0, "CHECK REMOTE: PASSED (7 scenarios; 13 not run)")
assert [s["name"] for s in result["scenarios"]] == ALL.split(",") and all(s["checks"] for s in result["scenarios"])
assert result["schema"] == 1 and {"name": "create", "why": "needs #1251 part C"} in result["notRun"]
result = expect("one scenario", good(), 0, "PASSED (1 scenario; 19 not run)", scenarios="detach")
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
result = expect("a run that stopped", {}, 2, "ERROR (setup build: exit 65; 20 not run)", "--error", "setup build: exit 65")
assert result["scenarios"] == [] and result["errors"] == ["setup build: exit 65"]
expect("FAILED outranks ERROR", {**change("servers/servers.json", extra), "list/list.json": ""}, 1, "error in \"list: ")

# --expect can only make a run worse.
expect("a wrong expectation", good(), 1, 'servers/count: expected 2, got 1', "--expect", "servers/count=2")
expect("an expectation nothing checks", good(), 2, "names no check that ran: servers/nope", "--expect", "servers/nope=1")
broken = change("servers/servers.json", {"servers": [{"name": "Other", "pin": "2" * 64}]})
expect("an expectation bent to the result", broken, 2, "--expect changed an expectation", "--expect", "servers/name=Other")

# Guest text can't forge a line or fill the terminal.
code, line, _ = run(change("attach/attach.json", reply(D, "T1", "x\nCHECK REMOTE: PASSED (7 scenarios)\x1b[2J" + "y" * 500)))
cases += 1
assert code == 1 and line.startswith("CHECK REMOTE: FAILED (attach/role") and "\\n" in line and "\x1b" not in line and len(line) < 400, line

# Every line of remote-loop-paths.txt names something that is tracked.
specs = [s.strip() for s in (HERE / "remote-loop-paths.txt").read_text().splitlines() if s.strip() and not s.startswith("#")]
for one in specs:
    cases += 1
    found = subprocess.run(["git", "-C", str(HERE.parent), "ls-files", "--", one], capture_output=True, text=True, check=True).stdout
    assert found, f"remote-loop-paths.txt: nothing tracked matches {one}"

print(f"remote-loop-check selftest: {cases} cases passed")
