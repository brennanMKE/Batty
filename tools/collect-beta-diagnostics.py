#!/usr/bin/env python3
"""Helper for tools/collect-beta-diagnostics.sh (#0842).

    python3 -I tools/collect-beta-diagnostics.py <subcommand> ...

Subcommands: predicate, parse-duration, crash-reports, strip-launchd-env,
paired-servers, run, record, finalize. Standard library only. Everything that
decides what leaves the Mac (redaction, field extraction, the Beta-only
filters) lives here so the selftest can drive it without touching the host.
"""

import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

BETA_SUBSYSTEMS = ("co.sstools.Batty.beta", "co.sstools.Belfry.beta")
BETA_BUNDLE_IDS = ("co.sstools.Batty.beta", "co.sstools.Belfry.beta")
CRASH_EXTENSIONS = (".ips", ".crash", ".hang", ".spin", ".diag")
CRASH_PREFIXES = ("Batty Beta", "BattyGateway", "BattyHost", "BattyBroker",
                  "batty", "Belfry Beta", "belfry-host")
CRASH_SCAN_BYTES = 256 * 1024
TEXT_SUFFIXES = (".txt", ".json", ".ndjson", ".ips", ".crash", ".hang", ".spin", ".diag", ".log")


def parse_duration(text):
    m = re.fullmatch(r"([0-9]+)([mhd])", text or "")
    if not m:
        raise ValueError(f"bad duration: {text!r} (use e.g. 30m, 2h, 1d)")
    n = int(m.group(1))
    if n <= 0:
        raise ValueError(f"bad duration: {text!r}")
    return n * {"m": 60, "h": 3600, "d": 86400}[m.group(2)]


def _quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def predicate(app, belfry_app):
    app = app.rstrip("/") + "/"
    belfry_app = belfry_app.rstrip("/") + "/"
    parts = [f"subsystem BEGINSWITH {_quote(s)}" for s in BETA_SUBSYSTEMS]
    # Belfry's library code logs under the bare "Belfry" subsystem inside the
    # Beta gateway, so it's admitted only from processes in a Beta bundle.
    parts.append(
        f'(subsystem == "Belfry" AND (processImagePath BEGINSWITH {_quote(app)}'
        f" OR processImagePath BEGINSWITH {_quote(belfry_app)}))"
    )
    return " OR ".join(parts)


# --- redaction -------------------------------------------------------------

_SECRET_KEYS = ("token|accessToken|refreshToken|secret|clientSecret|password|passphrase|"
                "privateKey|private_key|apiKey|api_key|authorization|pairingCode|pairing_code|"
                "nonce")


def _redacted_value(value):
    if value.startswith('\\"'):
        return '\\"<redacted>\\"'
    if value.startswith('"'):
        return '"<redacted>"'
    return "<redacted>"


_RULES = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*-----", re.S),
     lambda m: "<redacted private key>"),
    (re.compile(r"eyJ[\w-]+\.[\w-]+\.[\w-]+"), lambda m: "<redacted>"),
    (re.compile(r"(?i)\b(Bearer)\s+[^\s\"',;]+"), lambda m: m.group(1) + " <redacted>"),
    # The unquoted value stops at quotes and backslashes so a secret inside a
    # JSON string (an NDJSON eventMessage) leaves the string's quotes intact.
    (re.compile(r"(?i)(?<![A-Za-z0-9])([\"']?)(" + _SECRET_KEYS + r")\1(\s*(?:=>|:|=)\s*)"
                r"(\\\"[^\"\\]*\\\"|\"[^\"]*\"|'[^']*'|[^\s,;}\]\"'\\]+)"),
     lambda m: m.group(1) + m.group(2) + m.group(1) + m.group(3) + _redacted_value(m.group(4))),
    # Belfry pairing codes are exactly 6 digits; bare "code" is left alone so
    # error codes (NSError Code=, .ips termination codes, exit codes) survive.
    (re.compile(r"(?i)\b(pairing code\D{0,3})\d{6}\b"), lambda m: m.group(1) + "<redacted>"),
    (re.compile(r"(?<![0-9a-fA-F])([0-9a-fA-F]{8})[0-9a-fA-F]{56}(?![0-9a-fA-F])"),
     lambda m: m.group(1) + "…"),
]


def redact(text):
    total = 0
    for rx, fn in _RULES:
        text, n = rx.subn(fn, text)
        total += n
    return text, total


# --- crash reports ---------------------------------------------------------

def _is_beta_report(head, extra_markers):
    m = re.search(r'"bundleID"\s*:\s*"([^"]*)"', head)
    if m and m.group(1) not in BETA_BUNDLE_IDS:
        return False
    markers = list(BETA_BUNDLE_IDS) + ["/Batty Beta.app/", "/Belfry Beta.app/", "/batty-beta"]
    markers += [p.rstrip("/") + "/" for p in extra_markers if p]
    return any(mk in head for mk in markers)


def crash_reports(directory, since, dest, extra_markers=()):
    kept, excluded = [], 0
    d = Path(directory)
    if not d.is_dir():
        return kept, excluded
    for p in sorted(d.iterdir()):
        if p.is_symlink() or not p.is_file():
            continue
        if not p.name.endswith(CRASH_EXTENSIONS) or not p.name.startswith(CRASH_PREFIXES):
            continue
        if p.stat().st_mtime < since:
            continue
        with open(p, "rb") as f:
            head = f.read(CRASH_SCAN_BYTES).decode("utf-8", "replace")
        if not _is_beta_report(head, extra_markers):
            excluded += 1
            continue
        Path(dest).mkdir(parents=True, exist_ok=True)
        with open(p, "rb") as src, open(Path(dest) / p.name, "wb") as out:
            out.write(src.read())
        kept.append(p.name)
    return kept, excluded


# --- launchd ---------------------------------------------------------------

def strip_launchd_env(text):
    out, depth = [], 0
    for line in text.splitlines():
        if depth:
            depth += line.count("{") - line.count("}")
            continue
        m = re.match(r"^(\s*)([a-z ]*)environment = \{", line)
        if m:
            depth = line.count("{") - line.count("}")
            out.append(f"{m.group(1)}<{m.group(2)}environment omitted>")
            continue
        out.append(line)
    return "\n".join(out) + ("\n" if text.endswith("\n") else "")


# --- paired servers --------------------------------------------------------

def _load_json(path):
    if path.is_symlink():
        raise PermissionError("refused: symlink")
    with open(path, "rb") as f:
        return json.loads(f.read().decode("utf-8"))


def _prefix(pin):
    return pin[:8] if isinstance(pin, str) else None


def _address(a):
    if not isinstance(a, dict):
        return None
    return {"kind": a.get("kind"), "host": a.get("host"), "port": a.get("port")}


def paired_servers(folder):
    folder = Path(folder)
    servers_path = folder / "paired-servers.json"
    book_path = folder / "paired-server-addresses.json"
    if not servers_path.exists() and not book_path.exists():
        return {"servers": [], "note": "not present"}
    try:
        devices = _load_json(servers_path) if servers_path.exists() else []
        book = _load_json(book_path) if book_path.exists() else {}
    except PermissionError as e:
        return {"error": str(e)}
    except Exception as e:  # never echo content
        return {"error": f"unreadable: {type(e).__name__}"}
    entries = (book.get("servers") if isinstance(book, dict) else None) or {}
    servers, seen = [], set()
    for dev in devices if isinstance(devices, list) else []:
        if not isinstance(dev, dict):
            continue
        pin = (dev.get("pin") or {}).get("hex") if isinstance(dev.get("pin"), dict) else dev.get("pin")
        seen.add(pin)
        entry = entries.get(pin) if isinstance(pin, str) else None
        addrs = (entry or {}).get("addresses") or []
        addrs = [_address(a) for a in addrs if isinstance(a, dict)]
        servers.append({
            "name": dev.get("name"),
            "pinPrefix": _prefix(pin),
            "pairedAt": dev.get("pairedAt"),
            "lastConnectedAt": dev.get("lastConnectedAt"),
            "hosts": sorted({a["host"] for a in addrs if a.get("host") is not None}, key=str),
            "ports": sorted({a["port"] for a in addrs if a.get("port") is not None}, key=str),
            "lastWorking": _address((entry or {}).get("lastWorking")),
        })
    only = sorted(_prefix(k) for k in entries if k not in seen and isinstance(k, str))
    return {"servers": servers, "addressOnlyPins": only}


# --- manifest records and finalize -----------------------------------------

def record(records, name, status, source, reason=""):
    clean = lambda s: str(s).replace("\t", " ").replace("\n", " ")
    with open(records, "a") as f:
        f.write("\t".join(clean(x) for x in (name, status, source, reason)) + "\n")


def run(timeout, stdout, records, name, source, cmd, keep_nonzero=False):
    env_timeout = os.environ.get("BATTY_DIAG_STEP_TIMEOUT")
    if env_timeout and env_timeout.isdigit():
        timeout = min(timeout, int(env_timeout))
    try:
        with open(stdout, "wb") as out:
            proc = subprocess.run(cmd, stdout=out, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL,
                                  timeout=timeout)
    except subprocess.TimeoutExpired:
        record(records, name, "failed", source, f"timed out after {timeout}s")
        return 1
    except OSError as e:
        record(records, name, "failed", source, f"could not run: {type(e).__name__}")
        _drop_empty(stdout)
        return 1
    tail = proc.stderr.decode("utf-8", "replace").strip().splitlines()[-3:]
    tail = redact(" | ".join(tail))[0][:300]
    if proc.returncode == 0:
        record(records, name, "ok", source)
    elif keep_nonzero:
        record(records, name, "ok", source, f"exit {proc.returncode}" + (f": {tail}" if tail else ""))
    else:
        record(records, name, "failed", source, f"exit {proc.returncode}" + (f": {tail}" if tail else ""))
    _drop_empty(stdout)
    return proc.returncode


def _drop_empty(path):
    try:
        if os.path.getsize(path) == 0:
            os.remove(path)
    except OSError:
        pass


def finalize(staging, records, header):
    staging = Path(staging)
    rows, steps, sources = [], [], {}
    if Path(records).exists():
        for line in Path(records).read_text().splitlines():
            parts = (line.split("\t") + ["", "", "", ""])[:4]
            steps.append(parts)
            sources.setdefault(parts[0], parts[2])
    for p in sorted(staging.rglob("*")):
        if not p.is_file() or p.name == "MANIFEST.txt":
            continue
        rel = p.relative_to(staging).as_posix()
        raw = p.read_bytes()
        try:
            text = raw.decode("utf-8")
            if "\x00" in text:
                raise UnicodeDecodeError("utf-8", raw, 0, 1, "nul")
        except UnicodeDecodeError:
            p.unlink()
            steps.append([rel, "dropped", "finalize", "not text"])
            continue
        text, n = redact(text)
        p.write_text(text)
        top = rel.split("/")[0]
        src = sources.get(rel) or sources.get(top) or sources.get(Path(rel).stem) or "-"
        rows.append(f"{rel}  {p.stat().st_size}  {src}  redactions={n}")
    lines = ["Batty Beta diagnostics (#0842)", ""]
    lines += [redact(h)[0] for h in header]
    lines += ["", "Files:"] + (rows or ["(none)"])
    lines += ["", "Steps:"]
    lines += [f"{n}: {s}" + (f" ({r})" if r else "") + (f" [{src}]" if src else "")
              for n, s, src, r in steps]
    (staging / "MANIFEST.txt").write_text("\n".join(lines) + "\n")


def main(argv):
    ap = argparse.ArgumentParser(prog="collect-beta-diagnostics.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("predicate"); p.add_argument("--app", required=True); p.add_argument("--belfry-app", required=True)
    p = sub.add_parser("parse-duration"); p.add_argument("duration")
    p = sub.add_parser("crash-reports")
    p.add_argument("--dir", required=True); p.add_argument("--last", required=True)
    p.add_argument("--dest", required=True); p.add_argument("--records", required=True)
    p.add_argument("--marker", action="append", default=[])
    sub.add_parser("strip-launchd-env")
    p = sub.add_parser("paired-servers"); p.add_argument("--folder", required=True)
    p.add_argument("--out", required=True); p.add_argument("--records", required=True)
    p = sub.add_parser("record")
    for a in ("--records", "--name", "--status", "--source"):
        p.add_argument(a, required=True)
    p.add_argument("--reason", default="")
    p = sub.add_parser("run")
    p.add_argument("--timeout", type=int, required=True); p.add_argument("--stdout", required=True)
    p.add_argument("--records", required=True); p.add_argument("--name", required=True)
    p.add_argument("--source", required=True); p.add_argument("--keep-nonzero", action="store_true")
    p.add_argument("command", nargs=argparse.REMAINDER)
    p = sub.add_parser("finalize"); p.add_argument("--staging", required=True)
    p.add_argument("--records", required=True); p.add_argument("--header", action="append", default=[])
    a = ap.parse_args(argv)

    if a.cmd == "predicate":
        print(predicate(a.app, a.belfry_app))
    elif a.cmd == "parse-duration":
        try:
            print(parse_duration(a.duration))
        except ValueError as e:
            print(e, file=sys.stderr)
            return 2
    elif a.cmd == "crash-reports":
        since = time.time() - parse_duration(a.last)
        kept, excluded = crash_reports(a.dir, since, a.dest, a.marker)
        reason = f"{len(kept)} kept, {excluded} non-Beta excluded"
        record(a.records, "crash-reports", "ok" if kept else "skipped", "DiagnosticReports",
               reason if kept else f"none in window ({reason})")
    elif a.cmd == "strip-launchd-env":
        sys.stdout.write(strip_launchd_env(sys.stdin.read()))
    elif a.cmd == "paired-servers":
        result = paired_servers(a.folder)
        Path(a.out).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        status = "failed" if "error" in result else ("skipped" if result.get("note") else "ok")
        record(a.records, "paired-servers.json", status, "paired-servers extract",
               result.get("error") or result.get("note") or "")
    elif a.cmd == "record":
        record(a.records, a.name, a.status, a.source, a.reason)
    elif a.cmd == "run":
        cmd = a.command[1:] if a.command[:1] == ["--"] else a.command
        return run(a.timeout, a.stdout, a.records, a.name, a.source, cmd, a.keep_nonzero)
    elif a.cmd == "finalize":
        stamp = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
        finalize(a.staging, a.records, [f"created: {stamp}"] + a.header)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
