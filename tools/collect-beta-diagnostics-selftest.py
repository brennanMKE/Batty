#!/usr/bin/env python3
"""Offline cases for tools/collect-beta-diagnostics.sh and its helper (#0842).

    python3 -I tools/collect-beta-diagnostics-selftest.py

Runs the script against a fake HOME with stubbed log/launchctl/codesign/
batty-beta/belfry-beta on PATH; never queries the host's logs or agents.
"""

import importlib.util
import json
import os
import plistlib
import re
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "collect-beta-diagnostics.sh"
spec = importlib.util.spec_from_file_location("diag", HERE / "collect-beta-diagnostics.py")
diag = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diag)

cases = 0
failures = 0
PIN = "ab12cd34" + "0123456789abcdef" * 3 + "01234567"
PIN2 = "ff00ee11" + "fedcba9876543210" * 3 + "76543210"
CDHASH = "a" * 40
# Real codesign output: CDHash appears only at --verbose=3 (-dvvv), and a
# Developer ID signature carries Signed Time rather than Timestamp.
CODESIGN_STUB = """{
echo "Executable=$3"
echo "Identifier=co.sstools.Batty.beta.x"
echo "Format=Mach-O thin (arm64)"
echo "CodeDirectory v=20500 size=1234 flags=0x10000(runtime) hashes=30+7 location=embedded"
case "$*" in *--verbose=3*|*-dvvv*)
  echo "Hash type=sha256 size=32"
  echo "CandidateCDHash sha256=%s"
  echo "CandidateCDHashFull sha256=%s"
  echo "Hash choices=sha256"
  echo "CDHash=%s" ;;
esac
echo "Signature size=9000"
echo "Authority=Developer ID Application: Example (TEAMID1234)"
echo "Signed Time=Dec 9, 2026 at 10:00:00 AM"
echo "Info.plist=not bound"
echo "TeamIdentifier=TEAMID1234"
} >&2""" % (CDHASH, "a" * 64, CDHASH)
HEX64 = re.compile(r"(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])")


def expect(name, cond, info=""):
    global cases, failures
    cases += 1
    if cond:
        print(f"ok   {name}")
    else:
        failures += 1
        print(f"FAIL {name}\n{info}")


def write(path, text, mode=None):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    if mode:
        path.chmod(mode)
    return path


def stub(stubs, name, body):
    write(stubs / name, f'#!/bin/bash\necho "{name} $*" >> "$CALLS"\n{body}\n', 0o755)


def make_env(tmp, belfry=True, log_body='echo \'{"subsystem":"co.sstools.Batty.beta","eventMessage":"hi"}\'',
             batty_body='echo \'{"exitCode":0,"state":"running"}\'', extra_list=""):
    tmp = Path(tmp)
    home = tmp / "home"
    home.mkdir(exist_ok=True)
    stubs = tmp / "stubs"
    stubs.mkdir(exist_ok=True)
    stub(stubs, "log", log_body)
    stub(stubs, "codesign", CODESIGN_STUB)
    stub(stubs, "launchctl", '''
if [ "$1" = list ]; then
  printf 'PID\\tStatus\\tLabel\\n-\\t0\\tco.sstools.Batty.beta.broker\\n-\\t0\\tco.sstools.Batty.beta.extra\\n''' + extra_list + ''''
  exit 0
fi
case "$2" in
  */co.sstools.Batty.beta.broker) printf 'co.sstools.Batty.beta.broker = {\\n\\tstate = running\\n\\tinherited environment = {\\n\\t\\tSSH_AUTH_SOCK => /tmp/x\\n\\t}\\n\\tdefault environment = {\\n\\t\\tPATH => /usr/bin\\n\\t}\\n\\tpid = 4\\n}\\n' ;;
  *) echo "Could not find service in domain" >&2; exit 113 ;;
esac''')
    stub(stubs, "batty-beta", batty_body)
    if belfry:
        stub(stubs, "belfry-beta", 'echo \'{"ok":true}\'')
    env = {"HOME": str(home), "PATH": f"{stubs}:/usr/bin:/bin", "CALLS": str(tmp / "calls.log"),
           "TMPDIR": str(tmp) + "/"}
    return home, env


def make_app(path, bundle_id="co.sstools.Batty.beta", gateway=True):
    path = Path(path)
    (path / "Contents/Resources/bin").mkdir(parents=True)
    with open(path / "Contents/Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": bundle_id, "CFBundleShortVersionString": "1.6.0",
                       "CFBundleVersion": "1"}, f)
    if gateway:
        write(path / "Contents/Resources/bin/BattyGateway",
              f'#!/bin/bash\necho \'{{"pin":"{PIN}","protection":"keychain","sign":"ok"}}\'\n', 0o755)
    write(path / "Contents/Resources/bin/BattyHost", "#!/bin/bash\n", 0o755)
    return path


def run_script(tmp, env, *args):
    out = Path(tmp) / "out"
    p = subprocess.run(["/bin/bash", str(SCRIPT), "--out", str(out), *args], env=env,
                       capture_output=True, text=True, timeout=120)
    archives = sorted(out.glob("batty-beta-diagnostics-*.tar.gz")) if out.exists() else []
    return p, archives


def members(archive):
    with tarfile.open(archive) as t:
        return {m.name.lstrip("./"): t.extractfile(m).read().decode() for m in t.getmembers() if m.isfile()}


# --- unit cases ------------------------------------------------------------

pred = diag.predicate("/Applications/Batty Beta.app", "/Applications/Belfry Beta.app")
expect("predicate_includes_beta_subsystems_and_bundle_paths",
       pred == 'subsystem BEGINSWITH "co.sstools.Batty.beta" OR subsystem BEGINSWITH "co.sstools.Belfry.beta" OR '
               '(subsystem == "Belfry" AND (processImagePath BEGINSWITH "/Applications/Batty Beta.app/" OR '
               'processImagePath BEGINSWITH "/Applications/Belfry Beta.app/"))'
       and '== "co.sstools.Batty"' not in pred
       and not re.search(r'BEGINSWITH "co\.sstools\.(Batty|Belfry)"', pred)
       and 'BEGINSWITH "/tmp/a\\"b/"' in diag.predicate('/tmp/a"b', "/x"), pred)

ok = all(diag.parse_duration(d) for d in ("30m", "2h", "1d"))
bad = []
for d in ("2", "2s", "h", "-1h", "2h; rm"):
    try:
        diag.parse_duration(d)
        bad.append(d)
    except ValueError:
        pass
with tempfile.TemporaryDirectory() as tmp:
    _, env = make_env(tmp)
    p, archives = run_script(tmp, env, "--last", "2h; rm", "--app", f"{tmp}/none.app")
expect("duration_parsing", ok and not bad and p.returncode == 2 and not archives, f"{bad} {p.returncode}")

uuid = "6F1C2D3E-4A5B-6C7D-8E9F-0A1B2C3D4E5F"
txt, n = diag.redact(f"pin {PIN} cd {'b' * 40} id {uuid} long {'c' * 65}")
expect("redact_pins_to_prefix",
       n == 1 and f"pin {PIN[:8]}… " in txt and "b" * 40 in txt and uuid in txt and "c" * 65 in txt, txt)

secrets = ("-----BEGIN EC PRIVATE KEY-----\nMHcC\n-----END EC PRIVATE KEY-----\n"
           "jwt eyJhbGc.eyJzdWI.sig\nAuthorization header: Bearer abc.def\n"
           '"token": "x1"\npassword=hunter2\npairingCode: 123456\n"pairingCode": "042917"\nenter pairing code 042917\n')
keep = ('"exitCode" : 0\nlast exit code = 0\nexit code: 12345\nCDHash=' + "d" * 40 + "\n2026-12-09 10:00:00.123 pid=4123\n"
        'Error Domain=NSPOSIXErrorDomain Code=61 "Connection refused"\nOSStatus Code=-25300\n'
        '"termination":{"flags":0,"code":11,"namespace":"SIGNAL"}\nreaped pid=4123 code=0\n'
        "failed with code -25300\nNSURLErrorDomain code -1004\nstatus code 4096\npairing code 9876543\n")
txt, n = diag.redact(secrets + keep)
leaked = [s for s in ("MHcC", "eyJhbGc", "abc.def", "x1", "hunter2", "123456", "042917") if s in txt]
expect("redact_secrets", not leaked and keep in txt and n == 8, f"{leaked} n={n}\n{txt}")

ndjson = [json.dumps({"subsystem": "co.sstools.Batty.beta", "eventMessage": m}) for m in (
    "stream exited token=abc", "auth password='pw1' ok", 'auth secret="sec1" ok', "x apiKey: key1",
    "enter pairing code 042917", "Code=61 reaped code=0")]
txt, n = diag.redact("\n".join(ndjson) + "\n")
try:
    parsed = [json.loads(line) for line in txt.splitlines()]
except ValueError as e:
    parsed = None
    txt += f"\n{e}"
expect("redact_keeps_ndjson_parseable",
       parsed is not None and len(parsed) == len(ndjson) and n == 5
       and not any(s in txt for s in ("abc", "pw1", "sec1", "key1", "042917"))
       and parsed[-1]["eventMessage"] == "Code=61 reaped code=0", f"n={n}\n{txt}")

with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    write(folder / "paired-servers.json",
          f'[{{"pin":{{"hex":"{PIN}"}},"name":"gordon","pairedAt":1,"lastConnectedAt":2,'
          f'"permissions":3,"privateKey":"SECRETKEY"}}]')
    write(folder / "paired-server-addresses.json",
          f'{{"version":1,"servers":{{"{PIN}":{{"addresses":[{{"kind":"lan","host":"gordon.local","port":7000,'
          f'"serviceName":"svc"}},{{"kind":"tailnet","host":"100.1.2.3","port":7001}}],'
          f'"lastWorking":{{"kind":"lan","host":"gordon.local","port":7000}}}},"{PIN2}":{{"addresses":[]}}}}}}')
    res = diag.paired_servers(folder)
    s = str(res)
    srv = res["servers"][0]
    expect("paired_servers_extracts_only_allowed_fields",
           set(srv) == {"name", "pinPrefix", "pairedAt", "lastConnectedAt", "hosts", "ports", "lastWorking"}
           and srv["pinPrefix"] == PIN[:8] and srv["hosts"] == ["100.1.2.3", "gordon.local"]
           and srv["ports"] == [7000, 7001] and res["addressOnlyPins"] == [PIN2[:8]]
           and not HEX64.search(s) and "SECRETKEY" not in s and "privateKey" not in s
           and "permissions" not in s, s)

with tempfile.TemporaryDirectory() as tmp:
    t = Path(tmp)
    missing = diag.paired_servers(t / "nope")
    write(t / "bad/paired-servers.json", "GARBAGE-CONTENT{")
    garbage = diag.paired_servers(t / "bad")
    write(t / "real.json", "[]")
    (t / "link").mkdir()
    os.symlink(t / "real.json", t / "link/paired-servers.json")
    link = diag.paired_servers(t / "link")
    expect("paired_servers_missing_unreadable_symlink",
           missing.get("note") == "not present" and "error" in garbage
           and "GARBAGE" not in str(garbage) and "refused" in link.get("error", ""),
           f"{missing} {garbage} {link}")

with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp) / "reports"
    write(d / "Batty Beta-2026-12-09.ips", '{"bundleID":"co.sstools.Batty.beta"}\nbody')
    write(d / "BattyGateway-2026-12-09.ips", '{"procPath":"/Applications/Batty Beta.app/Contents/Resources/bin/BattyGateway"}')
    write(d / "Batty-2026-12-09.ips", '{"bundleID":"co.sstools.Batty"}')
    write(d / "BattyHost-2026-12-09.ips", '{"procPath":"/Applications/Batty.app/Contents/Resources/bin/BattyHost"}')
    old = write(d / "BattyBroker-old.ips", '{"bundleID":"co.sstools.Batty.beta"}')
    os.utime(old, (time.time() - 10 * 3600, time.time() - 10 * 3600))
    write(d / "Safari-2026.ips", '{"bundleID":"co.sstools.Batty.beta"}')
    write(Path(tmp) / "elsewhere.ips", '{"bundleID":"co.sstools.Batty.beta"}')
    os.symlink(Path(tmp) / "elsewhere.ips", d / "BattyHost-link.ips")
    kept, excluded = diag.crash_reports(d, time.time() - 7200, Path(tmp) / "dest")
    expect("crash_filter_keeps_beta_only",
           sorted(kept) == ["Batty Beta-2026-12-09.ips", "BattyGateway-2026-12-09.ips"] and excluded == 1,
           f"{kept} {excluded}")

launchd = ("svc = {\n\tstate = running\n\tinherited environment = {\n\t\tSSH_AUTH_SOCK => /x\n\t}\n"
           "\tdefault environment = {\n\t\tPATH => /usr/bin\n\t}\n\tenvironment = {\n\t\tFOO => 1\n\t}\n\tpid = 4\n}\n")
txt = diag.strip_launchd_env(launchd)
expect("launchd_env_blocks_stripped",
       "SSH_AUTH_SOCK" not in txt and "PATH =>" not in txt and "FOO" not in txt
       and "state = running" in txt and "pid = 4" in txt and txt.count("environment omitted>") == 3, txt)

# --- end-to-end cases ------------------------------------------------------

with tempfile.TemporaryDirectory() as tmp:
    token_line = json.dumps({"subsystem": "co.sstools.Batty.beta", "eventMessage": "stream exited token=SECRET-TOKEN"})
    home, env = make_env(tmp, log_body=f"echo '{token_line}'")
    app = make_app(Path(tmp) / "Batty Beta.app")
    write(app / "Contents/Resources/bin/batty", "#!/bin/bash\necho '{\"exitCode\":0}'\n", 0o755)
    belfry_dir = home / "Library/Application Support/co.sstools.Batty.beta/Belfry"
    write(belfry_dir / "device.key", "PRIVATE-MARKER")
    write(belfry_dir / "paired-servers.json", f'[{{"pin":{{"hex":"{PIN}"}},"name":"gordon"}}]')
    write(belfry_dir / "paired-server-addresses.json", f'{{"version":1,"servers":{{"{PIN}":{{"addresses":[]}}}}}}')
    write(home / "Library/Logs/DiagnosticReports/BattyGateway-x.ips",
          f'{{"procPath":"{app}/Contents/Resources/bin/BattyGateway","pin":"{PIN}"}}')
    p, archives = run_script(tmp, env, "--app", str(app), "--belfry-app", f"{tmp}/Belfry Beta.app")
    ok = p.returncode == 0 and len(archives) == 1
    info = p.stdout + p.stderr
    if ok:
        a = archives[0]
        m = members(a)
        manifest = m.get("MANIFEST.txt", "")
        calls = Path(env["CALLS"]).read_text()
        need = ["MANIFEST.txt", "versions.txt", "unified-log.ndjson", "gateway-self-check.json",
                "paired-servers.json", "launchd/co.sstools.Batty.beta.broker.txt",
                "crash-reports/BattyGateway-x.ips", "batty-status.json", "belfry-status.json", "binaries.txt"]
        blob = "\n".join(m.values())
        try:
            log_lines = [json.loads(line) for line in m.get("unified-log.ndjson", "").splitlines()]
        except ValueError:
            log_lines = []
        binaries = m.get("binaries.txt", "")
        ok = (p.stdout.strip() == str(a) and (a.stat().st_mode & 0o777) == 0o600
              and all(n in m for n in need)
              and all(n in manifest for n in m if n != "MANIFEST.txt")
              and not HEX64.search(blob) and "PRIVATE-MARKER" not in blob and "SSH_AUTH_SOCK" not in blob
              and len(log_lines) == 1 and "SECRET-TOKEN" not in blob
              and f"CDHash={CDHASH}" in binaries and "Signed Time=Dec 9, 2026" in binaries
              and "Authority=" not in binaries
              and re.search(r"log show --last 2h .*--predicate subsystem BEGINSWITH", calls) is not None)
        info += f"\n{sorted(m)}\n{manifest}"
    expect("end_to_end_full_fixture", ok, info)

with tempfile.TemporaryDirectory() as tmp:
    home, env = make_env(tmp, belfry=False)
    p, archives = run_script(tmp, env, "--app", f"{tmp}/missing.app", "--belfry-app", f"{tmp}/nb.app")
    ok = p.returncode == 0 and len(archives) == 1
    if ok:
        manifest = members(archives[0])["MANIFEST.txt"]
        ok = all(re.search(rf"{n}: skipped \([^)]*not present", manifest) for n in
                 ("gateway-self-check.json", "belfry-status.json", "paired-servers.json", "binaries.txt"))
    expect("end_to_end_nothing_installed", ok, p.stderr + (manifest if ok is not None and archives else ""))

with tempfile.TemporaryDirectory() as tmp:
    home, env = make_env(tmp, extra_list="-\\t0\\tco.sstools.Batty.broker\\n-\\t0\\tco.sstools.Belfry.host\\n")
    app = make_app(Path(tmp) / "Batty Beta.app")
    write(home / "Library/Application Support/co.sstools.Batty/Belfry/paired-servers.json",
          '[{"pin":{"hex":"x"},"name":"PROD-MARKER"}]')
    write(home / "Library/Logs/DiagnosticReports/BattyHost-prod.ips",
          '{"bundleID":"co.sstools.Batty","x":"PROD-MARKER"}')
    p, archives = run_script(tmp, env, "--app", str(app), "--belfry-app", f"{tmp}/nb.app")
    calls = Path(env["CALLS"]).read_text()
    prints = re.findall(r"launchctl print gui/\d+/(\S+)", calls)
    ok = (p.returncode == 0 and len(archives) == 1
          and "PROD-MARKER" not in "\n".join(members(archives[0]).values())
          and prints and all(".beta" in l for l in prints) and "co.sstools.Batty.beta.extra" in prints)
    expect("end_to_end_never_touches_prod", ok, f"{p.stderr}\n{prints}")

with tempfile.TemporaryDirectory() as tmp:
    home, env = make_env(tmp)
    app = make_app(Path(tmp) / "Batty.app", bundle_id="co.sstools.Batty")
    p, archives = run_script(tmp, env, "--app", str(app))
    expect("end_to_end_refuses_prod_app", p.returncode == 2 and not archives, p.stderr)

with tempfile.TemporaryDirectory() as tmp:
    home, env = make_env(tmp)
    app = make_app(Path(tmp) / "Batty Beta.app")
    belfry = make_app(Path(tmp) / "Belfry.app", bundle_id="co.sstools.Belfry", gateway=False)
    p, archives = run_script(tmp, env, "--app", str(app), "--belfry-app", str(belfry))
    expect("end_to_end_refuses_prod_belfry_app",
           p.returncode == 2 and not archives and not (Path(tmp) / "out").exists()
           and not Path(env["CALLS"]).exists() and not list(Path(tmp).glob("batty-beta-diag.*"))
           and "co.sstools.Belfry" in p.stderr, p.stderr)

with tempfile.TemporaryDirectory() as tmp:
    home, env = make_env(tmp, log_body="echo boom >&2; exit 1", batty_body="sleep 30")
    env["BATTY_DIAG_STEP_TIMEOUT"] = "2"
    p, archives = run_script(tmp, env, "--app", f"{tmp}/missing.app", "--belfry-app", f"{tmp}/nb.app")
    ok = p.returncode == 0 and len(archives) == 1
    manifest = members(archives[0])["MANIFEST.txt"] if ok else ""
    ok = ok and "unified-log.ndjson: failed (exit 1" in manifest and "batty-status.json: failed (timed out" in manifest
    expect("step_failure_is_recorded_not_fatal", ok, p.stderr + manifest)

print(f"\n{cases - failures}/{cases} passed")
sys.exit(1 if failures else 0)
