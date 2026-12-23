#!/usr/bin/env python3
"""Offline cases for scripts/notary-auth.sh and the scripts that use it.

    python3 -I tools/notary-auth-selftest.py

A fake xcrun first on PATH records every call. The run stops at once if xcrun
doesn't resolve to it, so nothing here can reach Apple. HOME is a temp dir
with a dummy key file.
"""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCRIPTS = HERE.parent / "scripts"
AUTH = SCRIPTS / "notary-auth.sh"
SETUP = SCRIPTS / "setup-keys.sh"
KEY_ID = "DWLP54ACTJ"
ISSUER = "69a6de6e-9f19-47e3-e053-5b8c7c11a4d1"
MARKER = "DUMMY-KEY-CONTENTS-MARKER"
OPTION_SETS = ("-euo pipefail", "-uo pipefail")
SUBMIT_TAIL = ["--wait", "--timeout", "30m"]
cases = 0
failures = 0
all_output = []


def expect(name, cond, info=""):
    global cases, failures
    cases += 1
    if cond:
        print(f"ok   {name}")
    else:
        failures += 1
        print(f"FAIL {name}\n{info}")


FAKE = """#!/bin/zsh -f
{ for a in "$@"; do print -r -- "$a"; done; print -r -- "--end--"; } >> "$FAKE_LOG"
[[ -n "${FAKE_OUT:-}" ]] && print -r -- "$FAKE_OUT"
exit ${FAKE_RC:-0}
"""


class Bench:
    def __init__(self, tmp):
        self.home = tmp / "home"
        self.bin = tmp / "bin"
        self.log = tmp / "calls.log"
        self.key = self.home / f".appstoreconnect/AuthKey_{KEY_ID}.p8"
        self.key.parent.mkdir(parents=True)
        self.key.write_text(MARKER + "\n")
        self.bin.mkdir()
        fake = self.bin / "xcrun"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        self.default_auth = ["--key", str(self.key), "--key-id", KEY_ID, "--issuer", ISSUER]
        found = self.zsh("whence -p xcrun", source=False).stdout.strip()
        if found != str(fake):
            sys.exit(f"stopping: xcrun resolves to {found!r}, not the fake one")

    def env(self, extra):
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("NOTARY_") and k != "BATTY_NOTARY_PROFILE"}
        env.update(HOME=str(self.home), PATH=f"{self.bin}:/usr/bin:/bin", FAKE_LOG=str(self.log))
        env.update(extra)
        return env

    def _run(self, argv, extra, cwd):
        self.log.write_text("")
        r = subprocess.run(argv, capture_output=True, text=True, env=self.env(extra), cwd=cwd)
        all_output.append(r.stdout + r.stderr)
        return r

    # -f: no startup files, so nothing can put another xcrun first on PATH.
    def zsh(self, body, opts="-euo pipefail", source=True, cwd="/", **extra):
        head = f"set {opts}\n" + (f'source "{AUTH}"\n' if source else "")
        return self._run(["zsh", "-f", "-c", head + body, "_"], extra, cwd)

    def script(self, path, *args, **extra):
        return self._run(["zsh", "-f", str(path), *args], extra, "/")

    def calls(self):
        out, cur = [], []
        for line in self.log.read_text().splitlines():
            if line == "--end--":
                out.append(cur)
                cur = []
            else:
                cur.append(line)
        return out


SHOW = 'print -rl -- "${NOTARY_AUTH[@]}"; print -r -- "route=$NOTARY_ROUTE"'


def shown(result):
    lines = result.stdout.splitlines()
    return lines[:-1], lines[-1].removeprefix("route=") if lines else ""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        b = Bench(Path(tmp).resolve())

        ok, info = True, ""
        for opts in OPTION_SETS:
            r = b.zsh("print done", opts, NOTARY_KEY_PATH="/nonexistent/x.p8", BATTY_NOTARY_PROFILE="old")
            ok = ok and r.returncode == 0 and r.stdout == "done\n" and r.stderr == "" and not b.calls()
            info += r.stdout + r.stderr
        expect("sourcing_is_silent_and_safe", ok, info)

        auth, route = shown(b.zsh(SHOW))
        expect("default_route_is_key_file",
               auth == b.default_auth and route == f"key file {b.key} (key ID {KEY_ID})", f"{auth} {route}")

        auth, _ = shown(b.zsh(SHOW, NOTARY_KEY_PATH="/k/a.p8", NOTARY_KEY_ID="KID", NOTARY_ISSUER="ISS"))
        by_id, _ = shown(b.zsh(SHOW, NOTARY_KEY_ID="KID"))
        expect("overrides_apply",
               auth == ["--key", "/k/a.p8", "--key-id", "KID", "--issuer", "ISS"]
               and by_id[1] == str(b.key.parent / "AuthKey_KID.p8"), f"{auth} {by_id}")

        auth, _ = shown(b.zsh(SHOW, NOTARY_PROFILE=""))
        expect("empty_profile_means_key_file", auth == b.default_auth, str(auth))

        auth, route = shown(b.zsh(SHOW, NOTARY_PROFILE="some profile"))
        r = b.zsh("notary_check", NOTARY_PROFILE="some profile", NOTARY_KEY_PATH="/nonexistent/x.p8")
        expect("profile_route_only_when_set",
               auth == ["--keychain-profile", "some profile"] and "'some profile'" in route
               and r.returncode == 0
               and b.calls() == [["notarytool", "history", "--keychain-profile", "some profile"]],
               f"{auth} {route} {b.calls()} {r.stderr}")

        r = b.zsh("notary_check")
        expect("check_passes_quietly",
               r.returncode == 0 and r.stdout + r.stderr == ""
               and b.calls() == [["notarytool", "history", *b.default_auth]], r.stderr + str(b.calls()))

        r = b.zsh("notary_check", NOTARY_KEY_PATH="/nonexistent/x.p8")
        expect("missing_key_fails_names_path",
               r.returncode == 1 and "/nonexistent/x.p8" in r.stderr and r.stdout == "" and not b.calls(),
               r.stdout + r.stderr)

        ok, info = True, ""
        for extra in ({}, {"NOTARY_PROFILE": "p"}):
            for body in ("notary_check", 'notary_submit "/d/x.dmg"'):
                r = b.zsh(body, BATTY_NOTARY_PROFILE="old", **extra)
                ok = (ok and r.returncode == 1 and "BATTY_NOTARY_PROFILE" in r.stderr
                      and "NOTARY_PROFILE=<name>" in r.stderr and not b.calls())
                info += r.stdout + r.stderr
        expect("old_variable_stops_check_and_submit", ok, info)

        ok, info = True, ""
        out = "\n".join(f"line{i}" for i in range(1, 9))
        for opts in OPTION_SETS:
            for extra, locked in (({}, False), ({"NOTARY_PROFILE": "p"}, True)):
                r = b.zsh("notary_check || exit 1", opts, FAKE_RC="69", FAKE_OUT=out, **extra)
                e = r.stderr
                ok = (ok and r.returncode == 1 and r.stdout == "" and len(b.calls()) == 1
                      and "line4" in e and "line8" in e and "line3" not in e
                      and ("locked" in e) == locked
                      and "store-credentials" not in e and "setup-keys" not in e)
                info += e
        expect("check_failure_shows_tail_once", ok, info)

        r = b.zsh('notary_submit "/d/My App.dmg"', FAKE_OUT="id: 1234")
        expect("submit_arguments",
               r.returncode == 0 and "id: 1234" in r.stdout and str(b.key) in r.stdout
               and b.calls() == [["notarytool", "submit", "/d/My App.dmg", *b.default_auth, *SUBMIT_TAIL]],
               r.stdout + r.stderr + str(b.calls()))

        spaced = b.home / "my keys/k.p8"
        spaced.parent.mkdir()
        spaced.write_text(MARKER + "\n")
        ok, info = True, ""
        for opts in OPTION_SETS:
            r = b.zsh('notary_submit "/d/My App.dmg" || exit 1', opts, FAKE_RC="1", FAKE_OUT="id: 1234",
                      NOTARY_KEY_PATH=str(spaced))
            e = r.stderr
            ok = (ok and r.returncode == 1 and len(b.calls()) == 1 and "id: 1234" in r.stdout
                  and "/d/My App.dmg" in e and "not necessarily a rejection" in e
                  and "don't submit again" in e and "notarytool info <id>" in e
                  and "notarytool log <id>" in e and f"'{spaced}'" in e)
            info += r.stdout + e
        pasted = re.search(r"^ *xcrun (notarytool history .*)$", e, re.M)
        if pasted:
            b.zsh("xcrun " + pasted.group(1), source=False)
            ok = ok and b.calls() == [["notarytool", "history", "--key", str(spaced),
                                       "--key-id", KEY_ID, "--issuer", ISSUER]]
        expect("submit_failure_message", ok and pasted is not None, info + str(b.calls()))

        ok, info = True, ""
        for args in ((), ("--help",), ("-x",)):
            r = b.script(SETUP, *args)
            ok = ok and r.returncode == 2 and "usage:" in r.stderr and not b.calls()
            info += f"{r.returncode} {r.stderr}"
        r = b.script(SETUP, "a-name")
        named = b.calls()
        r = b.script(SETUP, NOTARY_PROFILE="env-name")
        ok = (ok and [c[:3] for c in named] == [["notarytool", "store-credentials", "a-name"]]
              and [c[:3] for c in b.calls()] == [["notarytool", "store-credentials", "env-name"]])
        expect("setup_keys_needs_a_name", ok, info + str(named))

        finder = """key_line=$(grep -oE -- '--key +[^ ]+' "$SETUP_KEYS" 2>/dev/null | head -1)"""
        r = b.zsh(f'SETUP_KEYS="{SETUP}"\n{finder}\nprint -r -- "$key_line" | awk \'{{print $2}}\'', source=False)
        expect("export_import_still_find_key_path",
               r.stdout.strip() == f"~/.appstoreconnect/AuthKey_{KEY_ID}.p8"
               and all(finder in (SCRIPTS / f"{n}-release-credentials.sh").read_text() for n in ("export", "import")),
               r.stdout + r.stderr)

    expect("key_contents_never_printed", not any(MARKER in o for o in all_output))

    problems = []
    for name in ("release.sh", "build-beta.sh", "preflight.sh", "verify-dmg.sh"):
        if not re.search(r'^source "\$(SCRIPT_DIR|REPO/scripts)/notary-auth\.sh"$', (SCRIPTS / name).read_text(), re.M):
            problems.append(f"{name} doesn't source notary-auth.sh")
    for path in sorted(SCRIPTS.glob("*.sh")):
        if path == AUTH:
            continue
        for n, line in enumerate(path.read_text().splitlines(), 1):
            code = line.strip()
            if code.startswith(("#", "print ")):
                continue
            if "notarytool submit" in code or "--keychain-profile" in code:
                problems.append(f"{path.name}:{n}: {code}")
    for name in ("release.sh", "build-beta.sh"):
        staples = re.findall(r"^\s*xcrun stapler staple .*$", (SCRIPTS / name).read_text(), re.M)
        if len(staples) != 1 or '|| { notary_unfinished "$WORK_DMG"; ' not in staples[0]:
            problems.append(f"{name}: stapler staple isn't followed by notary_unfinished")
    expect("scripts_use_shared_file", not problems, "\n".join(problems))

    print(f"{cases - failures}/{cases} cases ok")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
