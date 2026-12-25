#!/usr/bin/env python3
"""Checks one scenario/mode of a tools/run-sparkle-update-vm.sh run (#0715, #0726 D).

    python3 -I tools/sparkle-update-check.py [--scenario update] --mode relaunch \\
        --baseline <guest>/baseline --after <guest>/after --logs <guest>/logs \\
        --expect-build <B> --b-host-cdhash <hash> --trigger-time 'YYYY-MM-DD HH:MM:SS' \\
        [--crashes <guest>/crashes] [--guest <guest>] [--out <dir>] [--from-version 1.6.6 --a-host-cdhash <hash>]

Scenarios: update (default), downgrade, protocol, exec-fail, host-crash,
stale-host, load.
--guest is the pulled guest results folder (default: the baseline's parent);
the non-update scenarios read their extra snapshots and time files from it.
For the A-only scenarios (protocol, host-crash, stale-host) the runner passes A's build
and BattyHost cdhash as --expect-build and --b-host-cdhash.

--from-version says that A is another version than B (the runner's --from), which
only `update` can be. `old-helper-handoff` is then checked too, with A's BattyHost
cdhash, and what B saves
and A didn't know has nothing to be compared with: it is reported as
`N/A <name>: <reason>`, never as passed. A list or object that A saved and B
doesn't still fails.

Each snapshot folder is what tools/vm-guest-sparkle.sh `snapshot` writes:
terminal-layout.json, ps.txt, host.txt, app.txt, pids/<label>, counter.txt,
and in `after` also counter-final.txt (not in stale-host, which ends the counter).

Prints one line per check (`PASS <name>`, `FAIL <name>: <detail>` or
`N/A <name>: <reason>`), writes the same lines to <out>/checks.txt and a list to
<out>/checks.json (`passed` is null for N/A) and the N/A ones to
<out>/not-applicable.txt. The checks
run in a fixed order and the first failure is the run's CHECK detail. Exit 0
when every check passed, 1 when one failed, 2 when an input is missing or
unreadable.
"""

import argparse
import json
import re
import sys
from pathlib import Path

UPDATE_ORDER = [
    "app-version",
    "helper-connection",
    "restore-attach",
    "host-binary",
    "host-pid",
    "topology",
    "project-link",
    "shell-pids",
    "counter",
    "orphans",
    "crashes",
    "broker-fresh",
]
CHECK_ORDER = UPDATE_ORDER + ["exit-status", "reminder-kept", "launched-once", "topology-live"]

# Focus, selection, sizes and titles legitimately change across a relaunch;
# the topology check compares ids and nesting only.
STRUCTURE_KEEP = {"id", "direction"}
TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})")
TSMS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})(?:\.(\d{3}))?")
EXEC_RE = re.compile(r"\bexec \S.* --resume \d+ sessions=(\d+) bytes=(\d+)")


class InputError(Exception):
    pass


class NotApplicable(str):
    """In place of a check's detail: why there is nothing to check."""


def read_text(path):
    try:
        return Path(path).read_text(errors="replace")
    except OSError as e:
        raise InputError(f"missing {path}: {e.strerror}")


def read_optional(path):
    p = Path(path)
    return p.read_text(errors="replace").strip() if p.is_file() else ""


def read_json(path):
    try:
        return json.loads(read_text(path))
    except json.JSONDecodeError as e:
        raise InputError(f"unparseable {path}: {e}")


def read_kv(path):
    out = {}
    for line in read_text(path).splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out.setdefault(k.strip(), v.strip())
    return out


def parse_ps(path):
    """pid -> (ppid, stat, tty, comm) from `ps -A -o pid=,ppid=,pgid=,stat=,tty=,lstart=,comm=`."""
    procs = {}
    for line in read_text(path).splitlines():
        parts = line.split(None, 10)
        if len(parts) < 11 or not parts[0].isdigit():
            continue
        pid, ppid, _pgid, stat, tty = parts[:5]
        procs[int(pid)] = (int(ppid), stat, tty, parts[10])
    return procs


def parse_host(path):
    """[(pid, cdhash or None)] from host.txt: `pid=N` lines, each followed by
    that pid's `codesign -dvvv` output."""
    hosts = []
    for line in read_text(path).splitlines():
        if line.startswith("pid="):
            hosts.append([int(line[4:].strip()), None])
        elif line.startswith("CDHash=") and hosts and hosts[-1][1] is None:
            hosts[-1][1] = line[7:].strip()
    return [tuple(h) for h in hosts]


def structure(node):
    if isinstance(node, dict):
        return {k: structure(v) for k, v in sorted(node.items())
                if k in STRUCTURE_KEEP or isinstance(v, (dict, list))}
    if isinstance(node, list):
        return [structure(v) for v in node]
    return node


def new_fields(base, after, path=""):
    """What `after`, written by a newer version, has more than `base`: the paths
    of its new fields, or None when anything of `base` is gone or different.
    Another copy of the Windows is never only a new field."""
    if isinstance(base, dict) and isinstance(after, dict):
        out = []
        for k, v in base.items():
            sub = new_fields(v, after[k], f"{path}{k}.") if k in after else None
            if sub is None:
                return None
            out += sub
        for k in after.keys() - base.keys():
            if k in STRUCTURE_KEEP or k in ("pane", "split") or k.startswith("windows"):
                return None
            out.append(path + k)
        return sorted(out)
    if isinstance(base, list) and isinstance(after, list):
        if len(base) != len(after):
            return None
        out = []
        for b, a in zip(base, after):
            sub = new_fields(b, a, path)
            if sub is None:
                return None
            out += sub
        return sorted(set(out))
    return [] if base == after else None


def walk(node):
    if isinstance(node, dict):
        yield node
        for v in node.values():
            yield from walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v)


def tab_ids(layout):
    ids = []
    for d in walk(layout):
        tabs = d.get("tabs")
        if isinstance(tabs, list):
            ids += [t.get("id") for t in tabs if isinstance(t, dict)]
    return ids


def project_sessions(layout):
    out = {}
    for w in layout.get("windows", []):
        for s in w.get("sessions", []):
            if s.get("projectID"):
                out[s["id"]] = {k: s.get(k) for k in ("projectID", "projectSymbol", "projectSymbolName", "background")}
    return out


def log_lines_after(logs_dir, trigger):
    lines = []
    for f in sorted(Path(logs_dir).glob("*.log")):
        for line in f.read_text(errors="replace").splitlines():
            m = TS_RE.match(line)
            if m and m.group(1) >= trigger:
                lines.append(line)
    return lines


def ancestors(procs, pid):
    seen = []
    while pid in procs and pid not in seen and pid > 1:
        seen.append(pid)
        pid = procs[pid][0]
    return seen + [pid]


def read_counter(path):
    vals = []
    for line in read_text(path).splitlines():
        line = line.strip()
        if line:
            if not line.isdigit():
                raise InputError(f"non-numeric counter line in {path}: {line!r}")
            vals.append(int(line))
    return vals


def stream_lines_after(logs_dir, since):
    """Like log_lines_after, but from stream.log alone when it exists, so a
    line copied into the per-topic logs is counted once."""
    stream = Path(logs_dir) / "stream.log"
    if not stream.is_file():
        return log_lines_after(logs_dir, since)
    out = []
    for line in stream.read_text(errors="replace").splitlines():
        m = TS_RE.match(line)
        if m and m.group(1) >= since:
            out.append(line)
    return out


def ts_ms(line):
    from datetime import datetime
    m = TSMS_RE.match(line)
    if not m:
        return None
    t = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S").timestamp()
    return int(t * 1000) + int(m.group(2) or 0)


def read_pid_dir(d, required=True):
    d = Path(d)
    if not d.is_dir():
        if required:
            raise InputError(f"missing {d}")
        return {}
    out = {}
    for f in sorted(d.iterdir()):
        txt = f.read_text().strip()
        if not txt.isdigit():
            raise InputError(f"bad pid file {f}")
        out[f.name] = int(txt)
    return out


class Snap:
    """One snapshot folder, as `vm-guest-sparkle.sh snapshot` writes it."""

    def __init__(self, d, final=False):
        d = Path(d)
        if not d.is_dir():
            raise InputError(f"missing snapshot folder {d}")
        self.dir = d
        self.layout = read_json(d / "terminal-layout.json")
        self.app = read_kv(d / "app.txt")
        self.hosts = parse_host(d / "host.txt")
        self.procs = parse_ps(d / "ps.txt")
        self.counter = read_counter(d / "counter.txt")
        self.final = read_counter(d / "counter-final.txt") if final else []
        self.host_pid = self.hosts[0][0] if self.hosts else None


class Ctx:
    def __init__(self, a, base, after, since, expect_build, cdhash, prefix=""):
        self.a, self.base, self.after = a, base, after
        self.since, self.expect_build, self.cdhash, self.prefix = since, expect_build, cdhash, prefix
        self.guest = Path(a.guest) if a.guest else Path(a.baseline).parent
        self.logs = log_lines_after(a.logs, since)
        self.stream = stream_lines_after(a.logs, since)
        self.pid_files = read_pid_dir(base.dir / "pids")
        crashes_dir = Path(a.crashes) if a.crashes else Path(a.logs).parent / "crashes"
        if not crashes_dir.is_dir():
            raise InputError(f"missing crash reports folder {crashes_dir}")
        self.crash_files = sorted(p.name for p in crashes_dir.glob("*.ips"))
        self.metrics = {}
        self.warnings = []
        self.from_version = getattr(a, "from_version", None)
        # Tabs added after the baseline that restore fresh by design (the
        # protocol runner's in-process Tabs).
        self.extra_fresh = 0


def exiter_tabs(c):
    d = c.guest / "exittabs"
    out = {}
    if d.is_dir():
        for f in sorted(d.iterdir()):
            parts = f.read_text().split()
            if len(parts) == 2 and parts[1].lstrip("-").isdigit():
                out[f.name] = (parts[0], int(parts[1]))
    return out


# --- shared checks --------------------------------------------------------------

def chk_app_version(c):
    b, a = c.base.app, c.after.app
    if b.get("pid") == a.get("pid"):
        return f"app pid unchanged ({a.get('pid')}): no relaunch"
    if a.get("version") != str(c.expect_build):
        return f"on-disk CFBundleVersion {a.get('version')} != {c.expect_build}"
    return None


def chk_helper_connection(c):
    # A -67065 on its own is not a failure (#0716): the first attempt
    # against the not-yet-exec'd host is rejected by design, and that
    # rejection nudges the host to restart in place. The app must end up
    # connected and attached, with no fallback.
    logs = c.logs
    rejections = sum("-67065" in l for l in logs)
    detail = None
    last_unavailable = max((k for k, l in enumerate(logs) if "terminal helper connection: unavailable" in l), default=-1)
    last_connected = max((k for k, l in enumerate(logs) if "connected to helper pid=" in l), default=-1)
    attached = any(re.search(r"restore: tabs=\d+ attach=[1-9]", l) for l in logs)
    rule = "fails on: final `terminal helper connection: unavailable`, `restore: helper unavailable`, `falls back to an in-process PTY`, or no restore with attach"
    if any("restore: helper unavailable" in l for l in logs):
        detail = "helper unavailable after update: restore: helper unavailable"
    elif any("falls back to an in-process PTY" in l for l in logs):
        detail = "helper unavailable after update: a Tab fell back to an in-process PTY"
    elif last_unavailable > last_connected:
        detail = "helper unavailable after update: terminal helper connection: unavailable (no later connect)"
    elif not attached:
        detail = "helper unavailable after update: no restore with attach"
    if detail:
        detail += f" (-67065 seen {rejections}x; {rule})"
    return detail


def last_restore(c):
    restore = [l for l in c.logs if "restore: tabs=" in l]
    if not restore:
        return None, "no `restore: tabs=` line after the trigger"
    m = re.search(r"restore: tabs=(\d+) attach=(\d+) exited=(\d+) fresh=(\d+)", restore[-1])
    if not m:
        return None, f"unparseable line: {restore[-1]}"
    return tuple(map(int, m.groups())), None


def chk_restore_attach(c):
    n = len(tab_ids(c.base.layout))
    # Exiter Tabs (update `populate full`) may end before B attaches; they
    # count as exited, never as fresh.
    e = len(exiter_tabs(c))
    got, err = last_restore(c)
    if err:
        return "restore-attach: " + err
    tabs, attach, exited, fresh = got
    k = c.extra_fresh
    ok = tabs == n + k and attach + exited == n and exited <= e and fresh == k
    return None if ok else (
        f"restore-attach: tabs={tabs} attach={attach} exited={exited} fresh={fresh}, expected {n} attached"
        + (f" (up to {e} exited)" if e else "") + (f" and {k} fresh" if k else ""))


def chk_host_binary(c):
    a_hosts = c.after.hosts
    if len(a_hosts) != 1:
        return f"host-binary: {len(a_hosts)} BattyHost processes after the update"
    if a_hosts[0][1] != c.cdhash:
        return f"host-binary: running cdhash {a_hosts[0][1]} != expected {c.cdhash}"
    return None


def chk_host_pid(c):
    b_pid, a_pid = c.base.host_pid, c.after.host_pid
    return None if (b_pid is not None and b_pid == a_pid and len(c.after.hosts) == 1) else (
        f"host-pid: baseline {b_pid}, after {[h[0] for h in c.after.hosts]}")


def chk_topology(c):
    b, a = structure(c.base.layout), structure(c.after.layout)
    same = b == a if not c.from_version else new_fields(b, a) is not None
    return None if same else "topology: Session, Pane, Tab ids or the split tree changed"


def live_ids(node, path=()):
    """Every id in `batty list --json`, with those of what it is in."""
    out = []
    if isinstance(node, dict):
        if isinstance(node.get("id"), str):
            path += (node["id"],)
            out.append(path)
        for v in node.values():
            out += live_ids(v, path)
    elif isinstance(node, list):
        for v in node:
            out += live_ids(v, path)
    return out


def chk_topology_live(c):
    """What B itself shows. The saved layout alone can still be the file that A wrote."""
    b, a = read_json(c.base.dir / "topology.json"), read_json(c.after.dir / "topology.json")
    if not live_ids(b) or str(a.get("pid")) != c.after.app.get("pid"):
        return f"topology-live: no list of A's, or not from the app that runs after the update ({a.get('pid')})"
    return None if live_ids(b) == live_ids(a) else (
        "topology-live: the Sessions, Panes and Tabs that the app lists changed")


def topology_new_fields(c):
    """With --from-version: one N/A for what only B saves."""
    new = new_fields(structure(c.base.layout), structure(c.after.layout))
    if not new:
        return []
    return [("topology/new-fields", NotApplicable(
        f"{c.from_version} doesn't save {', '.join(new)}, so there is nothing to compare"))]


def chk_old_helper_handoff(c):
    """The helper that hands over is the old one, with the old one's limits."""
    ended = [l for l in c.stream if "shutting every Terminal Session down" in l]
    if ended:
        return (f"old-helper-handoff: the {c.from_version} helper ended every terminal instead of handing over "
                f"(up to 1.6.6 it asks the new helper once, for 5 s): {ended[0]}")
    if not c.base.hosts or c.base.hosts[0][1] != c.a.a_host_cdhash:
        return f"old-helper-handoff: before the update the helper wasn't A's {c.a.a_host_cdhash}: {c.base.hosts}"
    mine = [l for l in c.stream if f"BattyHost[{c.base.host_pid}:" in l]
    if not any(EXEC_RE.search(l) for l in mine):
        return f"old-helper-handoff: the {c.from_version} helper {c.base.host_pid} never handed over (no `exec ... --resume`)"
    if not any("resumed from handoff" in l for l in mine):
        return "old-helper-handoff: the new helper didn't resume (no `resumed from handoff`)"
    return None


def chk_project_link(c):
    bp, ap = project_sessions(c.base.layout), project_sessions(c.after.layout)
    if not bp:
        return "project-link: no Project Session in the baseline"
    if bp != ap:
        lost = sorted(k for k in bp if bp[k] != ap.get(k))
        return f"project-link: lost or changed for Session(s) {', '.join(lost)}"
    return None


def chk_shell_pids(c, snap=None):
    snap = snap or c.after
    bad = []
    for label, pid in c.pid_files.items():
        if pid not in snap.procs:
            bad.append(f"{label}({pid}) gone")
        elif snap.host_pid is None or snap.host_pid not in ancestors(snap.procs, pid):
            bad.append(f"{label}({pid}) not under BattyHost {snap.host_pid}")
    if not c.pid_files:
        bad.append("no pid files in the baseline")
    return None if not bad else "shell-pids: " + "; ".join(bad)


def chk_counter(c):
    final, at_after = c.after.final, c.after.counter
    if not final:
        return "counter: counter-final.txt is empty"
    if final != list(range(1, len(final) + 1)):
        gap = next(i + 1 for i, v in enumerate(final) if v != i + 1)
        return f"counter: gap or repeat at line {gap}"
    if at_after and final[-1] <= at_after[-1]:
        return f"counter: not growing after the update (stuck at {final[-1]})"
    return None


def zombies(procs):
    return sorted(p for p, (_, stat, _, _) in procs.items() if stat.startswith("Z"))


def chk_orphans(c):
    procs, a_pid = c.after.procs, c.after.host_pid
    bad = []
    z = zombies(procs)
    if z:
        bad.append(f"zombies {z}")
    for p, (_, _, tty, comm) in sorted(procs.items()):
        if tty.startswith("ttys") and (a_pid is None or a_pid not in ancestors(procs, p)):
            bad.append(f"{p} {comm.rsplit('/', 1)[-1]} on {tty} outside BattyHost")
    host_procs = [p for p, v in procs.items() if v[3].rsplit("/", 1)[-1] == "BattyHost"]
    if len(host_procs) > 1:
        bad.append(f"{len(host_procs)} BattyHost processes")
    return None if not bad else "orphans: " + "; ".join(bad[:5])


def chk_crashes(c):
    crashes = [n for n in c.crash_files if n.startswith("Batty")]
    return None if not crashes else f"crashes: {', '.join(crashes)}"


def chk_app_crashes(c):
    crashes = [n for n in c.crash_files if n.startswith("Batty Beta")]
    return None if not crashes else f"crashes: {', '.join(crashes)}"


def chk_broker_fresh(c):
    broker_state = read_text(c.after.dir / "broker.txt").strip()
    b = read_optional(c.base.dir / "broker-pid.txt")
    a = read_optional(c.after.dir / "broker-pid.txt")
    if broker_state == "broker-stale":
        return "broker-stale: batty ping failed after the update until the broker was restarted"
    if not b or not a:
        return f"broker-fresh: no broker pid before ({b}) or after ({a}) the update"
    if b == a:
        return f"broker pid unchanged ({a}): the old broker is still serving"
    return None


# --- update extras (#0726 D6, #0808, #0805) ------------------------------------

def chk_exit_status(c):
    tabs = exiter_tabs(c)
    if not tabs:
        return "exit-status: no exiter Tabs recorded (exittabs/)"
    pids = read_pid_dir(c.guest / "exitpids", required=False)
    after_ids = {str(t).upper() for t in tab_ids(c.after.layout)}
    bad = []
    for label, (tid, code) in tabs.items():
        t = re.escape(tid)
        host = [int(m.group(1)) for l in c.stream
                for m in [re.search(rf"reaped session={t}\b.*status=(-?\d+)", l, re.I)] if m]
        app = [int(m.group(1)) for l in c.stream
               for m in [re.search(rf"exited (?:while away )?tab={t} status=(-?\d+)", l, re.I)] if m]
        if host != [code]:
            bad.append(f"{label}: host reaped statuses {host}, want [{code}]")
        if not app or set(app) != {code}:
            bad.append(f"{label}: app exit statuses {app}, want {code}")
        pid = pids.get(label)
        if pid is None:
            bad.append(f"{label}: no pid")
        elif pid in c.after.procs:
            bad.append(f"{label}: pid {pid} {'is a zombie' if c.after.procs[pid][1].startswith('Z') else 'still alive'}")
        if tid.upper() not in after_ids:
            bad.append(f"{label}: Tab {tid} missing from the after layout")
    return None if not bad else "exit-status: " + "; ".join(bad)


def chk_reminder_kept(c):
    sid = read_optional(c.guest / "reminder-session.txt")
    if not sid:
        return "reminder-kept: no reminder-session.txt"
    text = read_optional(c.after.dir / "reminders.json")
    if sid.upper() not in text.upper() or "sparkle-reminder" not in text:
        return f"reminder-kept: Reminder for Session {sid} missing after the update"
    return None


def chk_launched_once(c):
    """No Tab's program was started again, and Batty was opened once."""
    counts = {}
    for line in read_text(c.guest / "launches.txt").splitlines():
        if line.split():
            counts[line.split()[0]] = counts.get(line.split()[0], 0) + 1
    bad = [f"{k} started {n} times" for k, n in sorted(counts.items()) if n != 1]
    missing = sorted((set(c.pid_files) | set(exiter_tabs(c))) - set(counts))
    if missing:
        bad.append("no start recorded for " + ", ".join(missing))
    running = [p for p, v in c.after.procs.items() if v[3].endswith("/Contents/MacOS/Batty Beta")]
    logged = {m.group(1) for l in c.stream for m in [re.search(r" Batty Beta\[(\d+):", l)] if m} - {c.base.app.get("pid")}
    if len(running) != 1 or len(logged) > 1:
        bad.append(f"Batty Beta running as {running}, opened as {sorted(logged)} since the trigger")
    return None if not bad else "launched-once: " + "; ".join(bad)


def chk_quit_alert(c):
    q = read_optional(c.guest / "quit.txt")
    if not q.startswith("exited"):
        return f"quit-alert: A did not exit after the harness quit ({q or 'no quit.txt'})"
    if "confirmQuit" in read_text(c.guest / "defaults.txt"):
        return "quit-alert: co.sstools.Batty.confirmQuit was not at its default"
    return None


# --- downgrade (D3 handoff version) -----------------------------------------------

def chk_incompatible_logged(c):
    inc = [l for l in c.stream if re.search(r"replacement reads handoff \[[^\]]*\], this host writes \d+: incompatible", l)]
    down = [l for l in c.stream if "shutting every Terminal Session down" in l]
    if len(inc) != 1 or not down:
        return f"incompatible-logged: {len(inc)} incompatible line(s), {len(down)} shutdown line(s)"
    return None


def chk_no_exec(c):
    bad = [l for l in c.stream if EXEC_RE.search(l) or "resumed from handoff" in l]
    return None if not bad else f"no-exec: {bad[0]}"


def chk_old_host_gone(c):
    b = c.base.host_pid
    return None if b is not None and b not in c.after.procs else f"old-host-gone: baseline host {b} still running"


def chk_old_shells_reaped(c):
    alive = [f"{k}({p})" for k, p in c.pid_files.items() if p in c.after.procs]
    z = zombies(c.after.procs)
    if alive or z:
        return f"old-shells-reaped: alive {alive}, zombies {z}"
    return None


def chk_new_host(c):
    h = c.after.hosts
    if len(h) != 1 or h[0][0] == c.base.host_pid or h[0][1] != c.cdhash:
        return f"new-host: after {h}, baseline pid {c.base.host_pid}, want B's cdhash {c.cdhash}"
    return None


def chk_fresh_in_new_host(c):
    got, err = last_restore(c)
    if err:
        return "fresh-in-new-host: " + err
    tabs, attach, exited, fresh = got
    if attach != 0 or exited + fresh != tabs:
        return f"fresh-in-new-host: tabs={tabs} attach={attach} exited={exited} fresh={fresh}"
    if any("falls back to an in-process PTY" in l for l in c.logs):
        return "fresh-in-new-host: a Tab fell back to an in-process PTY"
    hp = c.after.host_pid
    out = [p for p, (_, _, tty, _) in c.after.procs.items()
           if tty.startswith("ttys") and (hp is None or hp not in ancestors(c.after.procs, p))]
    return None if not out else f"fresh-in-new-host: tty processes outside the new host {sorted(out)[:5]}"


# --- protocol (D3 protocol mismatch) ----------------------------------------------

def protocol_checks(a):
    base = Snap(a.baseline)
    g = Path(a.guest) if a.guest else Path(a.baseline).parent
    mm = Snap(g / "mismatch")
    after = Snap(a.after, final=True)
    c = Ctx(a, base, mm, a.trigger_time, a.expect_build, a.b_host_cdhash)
    r = []
    ok_mm = any("helper protocol mismatch" in l for l in c.logs)
    ok_vm = any("terminal helper connection: versionMismatch" in l for l in c.logs)
    r.append(("mismatch-logged", None if ok_mm and ok_vm else
              f"mismatch-logged: protocol mismatch line {ok_mm}, versionMismatch status {ok_vm}"))
    app = mm.app.get("pid", "")
    ping = read_optional(mm.dir / "ping.txt")
    bad = []
    if not app.isdigit() or int(app) not in mm.procs:
        bad.append(f"app pid {app!r} not running")
    if ping != "ok":
        bad.append(f"ping {ping or 'missing'}")
    if any(n.startswith("Batty") for n in c.crash_files):
        bad.append("crash reports " + ", ".join(n for n in c.crash_files if n.startswith("Batty")))
    r.append(("no-crash", None if not bad else "no-crash: " + "; ".join(bad)))
    bad = []
    if mm.host_pid != base.host_pid or len(mm.hosts) != 1:
        bad.append(f"host {[h[0] for h in mm.hosts]} != baseline {base.host_pid}")
    gone = [f"{k}({p})" for k, p in c.pid_files.items() if p not in mm.procs]
    if gone:
        bad.append("gone " + ", ".join(gone))
    if not mm.counter or not base.counter or mm.counter[-1] <= base.counter[-1]:
        bad.append("counter did not advance")
    r.append(("host-kept", None if not bad else "host-kept: " + "; ".join(bad)))
    mm1 = read_pid_dir(mm.dir / "pids", required=False).get("mm1")
    if mm1 is None or mm1 not in mm.procs:
        r.append(("new-tab-not-in-host", "new-tab-not-in-host: mm1 shell not running"))
    else:
        anc = ancestors(mm.procs, mm1)
        inside = base.host_pid in anc
        under_app = app.isdigit() and int(app) in anc
        r.append(("new-tab-not-in-host", None if under_app and not inside else
                  f"new-tab-not-in-host: mm1({mm1}) ancestors {anc}"))
    since = read_optional(g / "recover-time.txt") or a.trigger_time
    rc = Ctx(a, base, after, since, a.expect_build, a.b_host_cdhash, "recovered/")
    # The in-process Tabs the runner opened during the mismatch come back fresh.
    rc.extra_fresh = max(0, len(tab_ids(mm.layout)) - len(tab_ids(base.layout)))
    for name, f in (("restore-attach", chk_restore_attach), ("host-binary", chk_host_binary),
                    ("host-pid", chk_host_pid), ("shell-pids", chk_shell_pids), ("counter", chk_counter)):
        r.append(("recovered/" + name, f(rc)))
    return r, {}, []


# --- exec-fail (D4) ---------------------------------------------------------------

def exec_fail_checks(a):
    base = Snap(a.baseline)
    g = Path(a.guest) if a.guest else Path(a.baseline).parent
    stuck = Snap(g / "stuck")
    after = Snap(a.after, final=True)
    rec = read_optional(g / "recover-time.txt")
    swap = read_optional(g / "swap-time.txt") or a.trigger_time
    if not rec:
        raise InputError("missing recover-time.txt")
    c = Ctx(a, base, after, a.trigger_time, a.expect_build, a.b_host_cdhash)
    r = []
    errno = [l for l in c.stream if "probe couldn't start (errno 13)" in l]
    sig = [l for l in c.stream if "BattyHost" in l and re.search(r"code ?sign|requirement|-67\d{3}", l, re.I)]
    r.append(("refused-logged", None if errno or sig else "refused-logged: no probe refusal (errno 13 or code signing) logged"))
    early = [l for l in c.stream if EXEC_RE.search(l) and l[:19] < rec]
    r.append(("no-exec-while-unexecutable", None if not early else f"no-exec-while-unexecutable: {early[0]}"))
    bad = []
    if stuck.host_pid != base.host_pid or len(stuck.hosts) != 1:
        bad.append(f"host {[h[0] for h in stuck.hosts]} != baseline {base.host_pid}")
    gone = [f"{k}({p})" for k, p in c.pid_files.items() if p not in stuck.procs]
    if gone:
        bad.append("gone " + ", ".join(gone))
    if not stuck.counter or not base.counter or stuck.counter[-1] <= base.counter[-1]:
        bad.append("counter did not advance")
    r.append(("host-kept", None if not bad else "host-kept: " + "; ".join(bad)))
    probes = [l for l in c.stream if "probe couldn't start" in l and swap <= l[:19] < rec]
    try:
        from datetime import datetime
        secs = (datetime.strptime(rec, "%Y-%m-%d %H:%M:%S") - datetime.strptime(swap, "%Y-%m-%d %H:%M:%S")).total_seconds()
    except ValueError:
        secs = 0
    rate = round(len(probes) / secs, 2) if secs > 0 else None
    r.append(("probe-rate", None))
    metrics = {"probe_attempts": len(probes), "probe_window_secs": secs, "probes_per_sec": rate,
               "refusal": "errno 13" if errno else ("code signing" if sig else None)}
    rc = Ctx(a, base, after, rec, a.expect_build, a.b_host_cdhash, "recovered/")
    bad = []
    if not any("resumed from handoff" in l for l in rc.stream):
        bad.append("no `resumed from handoff` after the chmod +x")
    for f in (chk_host_pid, chk_host_binary, chk_restore_attach, chk_shell_pids, chk_counter):
        d = f(rc)
        if d:
            bad.append(d)
    r.append(("recovered", None if not bad else "recovered: " + "; ".join(bad)))
    r.append(("crashes", chk_crashes(c)))
    warn = [f"probe rate {rate}/s over {secs:.0f}s"] if rate and rate >= 0.5 else []
    return r, metrics, warn


# --- host-crash (D7) --------------------------------------------------------------

def kill_checks(a, g, sig, prefix, until=None):
    d = g / f"kill-{sig}"
    if not d.is_dir():
        raise InputError(f"missing {d}")
    before = read_kv(d / "before.txt")
    killed = int(before.get("host", "0") or 0)
    shells = [int(p) for p in before.get("shells", "").split() if p.isdigit()]
    since = read_text(d / "time.txt").strip()
    lines = [l for l in stream_lines_after(a.logs, since) if until is None or l[:19] < until]
    procs = parse_ps(d / "ps.txt")
    fresh_procs = parse_ps(d / "ps-fresh.txt")
    fresh = read_kv(d / "fresh.txt")
    layout = read_json(d / "terminal-layout.json") if (d / "terminal-layout.json").is_file() else {}
    r = []
    ping = read_optional(d / "ping.txt")
    app_before = before.get("app", "")
    r.append((prefix + "no-hang", None if ping.startswith("ok") and f"app={app_before}" in ping else
              f"{prefix}no-hang: {ping or 'no ping.txt'} (app before {app_before})"))
    # Batty connects again, to a new helper (#1175); an app without that gives up at once.
    noticed = any("terminal helper connection lost (" in l or "terminal helper connection: unavailable" in l for l in lines)
    lost = sum("helper error for a terminal: Lost the terminal helper." in l for l in lines)
    want = len(tab_ids(layout))
    # One error per connected Tab; a Tab connects only once it is first shown.
    r.append((prefix + "lost-helper-logged", None if noticed and 1 <= lost <= want else
              f"{prefix}lost-helper-logged: loss noticed {noticed}, {lost} lost-helper errors, expected 1 to {want} (one per shown Tab)"))
    alive = [p for p in shells if p in procs and not procs[p][1].startswith("Z")]
    r.append((prefix + "no-orphans", None if shells and not alive else
              f"{prefix}no-orphans: {len(shells)} shells, still alive {alive}"))
    z = zombies(procs)
    r.append((prefix + "no-zombies", None if not z else f"{prefix}no-zombies: {z}"))
    nh = fresh.get("host", "")
    r.append((prefix + "fresh-host", None if nh.isdigit() and int(nh) != killed else
              f"{prefix}fresh-host: host after {nh or 'none'}, killed {killed}"))
    k2 = fresh.get("k2", "")
    ok = nh.isdigit() and k2.isdigit() and int(nh) in ancestors(fresh_procs, int(k2))
    r.append((prefix + "next-tab-in-host", None if ok else f"{prefix}next-tab-in-host: k2 {k2 or 'none'} not under host {nh}"))
    k1 = fresh.get("k1", "")
    k1_in = nh.isdigit() and k1.isdigit() and int(nh) in ancestors(fresh_procs, int(k1))
    return r, {"k1_in_host": k1_in, "lost_helper_errors": lost, "tabs": want}


def host_crash_checks(a):
    base = Snap(a.baseline)
    g = Path(a.guest) if a.guest else Path(a.baseline).parent
    after = Snap(a.after, final=True)
    since = read_optional(g / "app-crash-time.txt") or a.trigger_time
    c = Ctx(a, base, after, since, a.expect_build, a.b_host_cdhash, "app-crash/")
    r = []
    for name, f in (("restore-attach", chk_restore_attach), ("host-pid", chk_host_pid),
                    ("shell-pids", chk_shell_pids), ("counter", chk_counter),
                    ("topology", chk_topology), ("orphans", chk_orphans)):
        r.append(("app-crash/" + name, f(c)))
    metrics = {}
    segv_time = read_optional(g / "kill-SEGV" / "time.txt") or None
    for sig, prefix, until in (("KILL", "kill/", segv_time), ("SEGV", "segv/", None)):
        kr, km = kill_checks(a, g, sig, prefix, until)
        r += kr
        metrics[sig] = km
    host_ips = [n for n in c.crash_files if n.startswith("BattyHost")]
    r.append(("segv/crash-report", None if host_ips else "segv/crash-report: no BattyHost*.ips within 60 s"))
    r.append(("crashes", chk_app_crashes(c)))
    return r, metrics, []


# --- stale-host (#0965) -------------------------------------------------------------

def stale_host_checks(a):
    base = Snap(a.baseline)
    g = Path(a.guest) if a.guest else Path(a.baseline).parent
    # No counter-final.txt: the counter ended with the host the step booted out.
    after = Snap(a.after)
    stale = read_kv(g / "stale-host.txt")
    stale_pid = int(stale.get("pid", "0") or 0)
    if not stale_pid:
        raise InputError("missing stale-host.txt pid")
    since = read_optional(g / "stale-time.txt") or a.trigger_time
    c = Ctx(a, base, after, since, a.expect_build, a.b_host_cdhash, "stale/")
    r = []
    logged = any("replacing the terminal helper (rejected" in l for l in c.stream)
    r.append(("replacement-logged", None if logged else
              "replacement-logged: no `replacing the terminal helper (rejected` line"))
    r.append(("stale-gone", None if stale_pid not in after.procs else
              f"stale-gone: stale host {stale_pid} still running"))
    h = after.hosts
    bad = []
    if len(h) != 1:
        bad.append(f"{len(h)} BattyHost processes")
    else:
        pid, cdhash = h[0]
        if pid in (stale_pid, base.host_pid):
            bad.append(f"host pid {pid} is the stale or baseline host")
        if cdhash != c.cdhash:
            bad.append(f"cdhash {cdhash} != the app's BattyHost {c.cdhash}")
        comm = after.procs.get(pid, (0, "", "", ""))[3]
        if not comm.endswith(".app/Contents/Resources/bin/BattyHost"):
            bad.append(f"executable {comm or '?'} is not the app's BattyHost")
        if not any(f"connected to helper pid={pid}" in l for l in c.stream):
            bad.append(f"no `connected to helper pid={pid}`")
    r.append(("new-host", None if not bad else "new-host: " + "; ".join(bad)))
    r.append(("fresh-in-new-host", chk_fresh_in_new_host(c)))
    r.append(("crashes", chk_crashes(c)))
    return r, {"stale_pid": stale_pid}, []


# --- load (D5) --------------------------------------------------------------------

def load_extras(c):
    metrics, warn = {}, []
    s = c.stream
    ex = [l for l in s if EXEC_RE.search(l)]
    if ex:
        m = EXEC_RE.search(ex[-1])
        metrics["sessions"], metrics["bytes"] = int(m.group(1)), int(m.group(2))
    def first(pred):
        return next((l for l in s if pred(l)), None)
    det = first(lambda l: "replacement detected" in l or "exec deferred" in l)
    exl = first(lambda l: EXEC_RE.search(l) is not None)
    res = first(lambda l: "resumed from handoff" in l)
    if det and exl:
        metrics["export_ms"] = ts_ms(exl) - ts_ms(det)
    if exl and res:
        metrics["exec_to_resume_ms"] = ts_ms(res) - ts_ms(exl)
    new_pid = c.after.app.get("pid", "")
    mine = [l for l in s if f"[{new_pid}:" in l]
    rl = next((l for l in mine if "restore: tabs=" in l), None)
    if mine and rl:
        metrics["restore_ms"] = ts_ms(rl) - min(ts_ms(l) for l in mine)
        if metrics["restore_ms"] > 1000:
            warn.append(f"restore_ms={metrics['restore_ms']}")
    rows = []
    rss = c.guest / "rss.csv"
    if rss.is_file():
        for line in rss.read_text().splitlines()[1:]:
            p = line.split(",")
            if len(p) == 3 and p[1].isdigit():
                rows.append((int(p[0]), int(p[1]), int(p[2]) if p[2].isdigit() else None))
    metrics["rss"] = rows
    n = len(tab_ids(c.base.layout))
    grow_kb, abs_kb = 64 * 1024, (n * 2 + 256) * 1024
    metrics["rss_thresholds_kb"] = {"growth": grow_kb, "absolute": abs_kb, "tabs": n}
    if len(rows) < 2:
        detail = "rss-bounded: fewer than two RSS samples"
    else:
        start, end = rows[0][1], rows[-1][1]
        detail = None if end <= start + grow_kb and end <= abs_kb else (
            f"rss-bounded: host RSS {start} KB -> {end} KB (limits +{grow_kb} KB, {abs_kb} KB)")
    return detail, metrics, warn


SCENARIOS = ("update", "downgrade", "protocol", "exec-fail", "host-crash", "stale-host", "load")


def run_checks(a):
    """[(name, detail-or-None)], metrics, warnings."""
    if not Path(a.logs).is_dir():
        raise InputError(f"missing logs folder {a.logs}")
    sc = getattr(a, "scenario", "update") or "update"
    if getattr(a, "from_version", None) and sc != "update":
        raise InputError("--from-version works only with --scenario update")
    if getattr(a, "from_version", None) and not getattr(a, "a_host_cdhash", None):
        raise InputError("--from-version needs --a-host-cdhash")
    if not re.fullmatch(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d", a.trigger_time):
        raise InputError(f"no trigger time: {a.trigger_time!r}")
    if sc == "protocol":
        return protocol_checks(a)
    if sc == "exec-fail":
        return exec_fail_checks(a)
    if sc == "host-crash":
        return host_crash_checks(a)
    if sc == "stale-host":
        return stale_host_checks(a)
    base, after = Snap(a.baseline), Snap(a.after, final=True)
    c = Ctx(a, base, after, a.trigger_time, a.expect_build, a.b_host_cdhash)
    if sc == "downgrade":
        order = [("incompatible-logged", chk_incompatible_logged), ("no-exec", chk_no_exec),
                 ("old-host-gone", chk_old_host_gone), ("old-shells-reaped", chk_old_shells_reaped),
                 ("new-host", chk_new_host), ("fresh-in-new-host", chk_fresh_in_new_host),
                 ("topology", chk_topology), ("project-link", chk_project_link),
                 ("app-version", chk_app_version), ("crashes", chk_crashes)]
        return [(n, f(c)) for n, f in order], {}, []
    fns = {"app-version": chk_app_version, "helper-connection": chk_helper_connection,
           "restore-attach": chk_restore_attach, "host-binary": chk_host_binary,
           "host-pid": chk_host_pid, "topology": chk_topology, "project-link": chk_project_link,
           "shell-pids": chk_shell_pids, "counter": chk_counter, "orphans": chk_orphans,
           "crashes": chk_crashes, "broker-fresh": chk_broker_fresh,
           "exit-status": chk_exit_status, "reminder-kept": chk_reminder_kept,
           "launched-once": chk_launched_once, "topology-live": chk_topology_live}
    if sc == "load":
        res = [(n, fns[n](c)) for n in UPDATE_ORDER]
        d, m, w = load_extras(c)
        return res + [("rss-bounded", d)], m, w
    order = CHECK_ORDER + (["quit-alert"] if a.mode == "onquit" else [])
    fns["quit-alert"] = chk_quit_alert
    fns["old-helper-handoff"] = chk_old_helper_handoff
    if c.from_version:
        # Before the checks that a lost handoff fails, so it is the run's detail.
        order = order[:1] + ["old-helper-handoff"] + order[1:]
    res = [(n, fns[n](c)) for n in order]
    if c.from_version:
        res += topology_new_fields(c)
    return res, {}, []


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--scenario", default="update", choices=SCENARIOS)
    p.add_argument("--mode", required=True)
    p.add_argument("--baseline", required=True)
    p.add_argument("--after", required=True)
    p.add_argument("--logs", required=True)
    p.add_argument("--expect-build", required=True)
    p.add_argument("--b-host-cdhash", required=True)
    p.add_argument("--trigger-time", required=True)
    p.add_argument("--from-version")
    p.add_argument("--a-host-cdhash")
    p.add_argument("--crashes")
    p.add_argument("--guest")
    p.add_argument("--out")
    a = p.parse_args(argv)
    try:
        results, metrics, warnings = run_checks(a)
    except InputError as e:
        print(f"ERROR {a.scenario}/{a.mode}: {e}", file=sys.stderr)
        return 2
    skipped = [f"{n}: {d}" for n, d in results if isinstance(d, NotApplicable)]
    lines = [f"PASS {n}" if d is None else f"{'N/A' if isinstance(d, NotApplicable) else 'FAIL'} {n}: {d}" for n, d in results]
    print("\n".join(lines))
    if a.out:
        out = Path(a.out)
        out.mkdir(parents=True, exist_ok=True)
        (out / "checks.txt").write_text("\n".join(lines) + "\n")
        (out / "checks.json").write_text(json.dumps(
            [{"name": n, "passed": None if isinstance(d, NotApplicable) else d is None, "detail": d} for n, d in results], indent=2) + "\n")
        if skipped:
            (out / "not-applicable.txt").write_text("\n".join(skipped) + "\n")
        (out / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
        if warnings:
            (out / "warnings.txt").write_text("\n".join(warnings) + "\n")
    for w in warnings:
        print(f"WARN {w}")
    return 0 if all(d is None or isinstance(d, NotApplicable) for _, d in results) else 1


if __name__ == "__main__":
    sys.exit(main())
