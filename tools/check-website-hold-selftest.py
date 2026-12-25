#!/usr/bin/env python3
"""Offline cases for tools/check-website-hold.py.

    python3 -I tools/check-website-hold-selftest.py [path/to/check-website-hold.py]

Builds small site fixtures in temporary folders. No rsync, no network.
"""

import contextlib
import importlib.util
import io
import os
import shlex
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
target = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "check-website-hold.py"
spec = importlib.util.spec_from_file_location("check_website_hold", target)
cwh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cwh)

REAL_SITE = HERE.parent / "website"
DEFAULT_HOLD = "/docs/\n/llms.txt\n/llms-full.txt\n"
cases = 0


def run(files, hold=DEFAULT_HOLD, extra=None, modes=None):
    with tempfile.TemporaryDirectory() as tmp:
        site = Path(tmp)
        if hold is not None:
            (site / ".deploy-hold").write_text(hold)
        for name, text in files.items():
            (site / name).parent.mkdir(parents=True, exist_ok=True)
            (site / name).write_text(text)
        # Explicit modes, so the result doesn't depend on the umask.
        site.chmod(0o755)
        for path in site.rglob("*"):
            path.chmod(0o755 if path.is_dir() else 0o644)
        for name, mode in (modes or {}).items():
            (site / name).chmod(mode)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cwh.main(["--site", str(site)] + (extra or []))
        for name in modes or {}:
            (site / name).chmod(0o755)
        return code, out.getvalue(), err.getvalue().replace(str(site), "SITE")


def expect(name, files, want, **kwargs):
    global cases
    code, out, err = run(files, **kwargs)
    assert code == want, f"{name}: exit {code}, want {want}\nstdout: {out}\nstderr: {err}"
    cases += 1
    return err


def page(body):
    return f"<!doctype html><html><body>\n{body}\n</body></html>\n"


expect("clean_site_passes", {"index.html": page(
    '<a href="changelog.html">c</a><link href="css/site.css"><a href="https://github.com/x/y">g</a><a href="#top">t</a>'
)}, 0, hold="/docs/\n")

err = expect("relative_link_to_held_page_fails", {"index.html": page('<a href="docs/index.html">d</a>')}, 1)
assert "index.html" in err and "docs/index.html" in err, f"relative_link_to_held_page_fails: stderr {err!r}"

expect("root_relative_and_directory_link_fails", {"index.html": page('<a href="/docs/">d</a>')}, 1)
expect("absolute_site_url_fails", {"index.html": page('<a href="https://batty.sstools.co/docs/cli/index.md">d</a>')}, 1)
expect("absolute_site_url_http_fails", {"index.html": page('<a href="http://batty.sstools.co/docs/">d</a>')}, 1)
expect("other_host_ignored", {"index.html": page('<a href="https://example.com/docs/index.html">d</a>')}, 0)
expect("query_and_fragment_stripped", {"index.html": page('<a href="llms.txt?x=1#y">l</a>')}, 1)
expect("similar_name_not_held", {"index.html": page(
    '<a href="docs.html">a</a><a href="docsearch/x.html">b</a><a href="llms.txt.bak">c</a>'
)}, 0)
expect("escaping_root_ignored", {"index.html": page('<a href="../docs/index.html">a</a>')}, 0)
expect("src_checked", {"index.html": page('<img src="docs/a.png">')}, 1)
expect("srcset_checked", {"index.html": page('<img srcset="ok.png 1x, docs/b.png 2x">')}, 1)
expect("meta_refresh_checked", {"index.html": page('<meta http-equiv="refresh" content="0; url=docs/">')}, 1)
expect("sitemap_loc_fails", {"sitemap.xml": "<urlset>\n<url><loc>https://batty.sstools.co/docs/index.html</loc></url>\n</urlset>\n"}, 1)
expect("robots_allow_checked", {"robots.txt": "User-agent: *\nAllow: /docs/\n"}, 1)
expect("robots_sitemap_only_passes", {"robots.txt": "User-agent: *\nSitemap: https://batty.sstools.co/sitemap.xml\n"}, 0)
expect("pages_inside_held_dir_not_scanned", {"docs/index.html": page('<a href="cli/index.html">c</a>')}, 0)

for bad in ("docs/\n", "/docs/*.md\n", "- /docs/\n"):
    expect(f"bad_hold_entry_rejected {bad.strip()!r}", {"index.html": page("")}, 2, hold=bad)

entries = cwh.parse_hold("# header\n\n  # indented comment\n/docs/\n\n/llms.txt\n")
assert [e.raw for e in entries] == ["/docs/", "/llms.txt"], f"comments_and_blanks_ignored: {entries}"
assert cwh.is_held("docs", entries) and cwh.is_held("docs/a/b.md", entries) and not cwh.is_held("llms.txt.bak", entries)
cases += 1

OK_PAGE = {"index.html": page(""), "appcast.xml": "<rss/>", "css/a b.css": ""}
err = expect("private_file_fails", OK_PAGE, 1, modes={"appcast.xml": 0o600})
assert err == "not readable by everyone: chmod a+r SITE/appcast.xml\n", err
err = expect("private_file_in_folder_fails", OK_PAGE, 1, modes={"css/a b.css": 0o640})
assert "css/a b.css" in err and "chmod a+r '" in err, err
err = expect("private_folder_and_file_both_named", OK_PAGE, 1, modes={"css": 0o700, "css/a b.css": 0o600})
assert err.count("chmod") == 2 and "chmod a+rx SITE/css\n" in err, err
err = expect("folder_not_searchable_by_owner_fails", OK_PAGE, 1, modes={"css": 0o644})
assert err == "not readable by everyone: chmod a+rx SITE/css\n", err
expect("folder_not_searchable_fails", OK_PAGE, 1, modes={"css": 0o744})
err = expect("private_site_folder_fails", OK_PAGE, 1, modes={".": 0o700})
assert err == "not readable by everyone: chmod a+rx SITE\n", err
expect("private_page_and_held_link_both_fail", {"index.html": page('<a href="docs/">d</a>')}, 1, modes={"index.html": 0o600})
expect("skip_modes_ignores_private_file", OK_PAGE, 0, modes={"appcast.xml": 0o600}, extra=["--skip-modes"])
expect("unsent_private_files_ignored", {
    **OK_PAGE, "docs/a.html": "", "llms.txt": "", "README.md": "", "css/README.md": "", "css/x.swp": "", "y.bak": "", ".DS_Store": "",
}, 0, modes={name: 0o600 for name in (
    "docs/a.html", "llms.txt", "README.md", "css/README.md", "css/x.swp", "y.bak", ".DS_Store", ".deploy-hold",
)} | {"docs": 0o700})
err = expect("only_the_anchored_path_is_held", {**OK_PAGE, "css/docs/a.html": ""}, 1, modes={"css/docs/a.html": 0o600})
assert "css/docs/a.html" in err, err

with tempfile.TemporaryDirectory() as tmp:
    site = Path(tmp)
    site.chmod(0o755)
    (site / ".deploy-hold").write_text("")
    os.symlink("nowhere", site / "link")
    assert cwh.private_paths(site, []) == [], "symlink_ignored"
cases += 1

deploy = (HERE.parent / "scripts/deploy-website.sh").read_text()
command = deploy[deploy.index("\nrsync "):].split('"$SITE_DIR/" "$DEST"')[0].replace("\\\n", " ")
words = shlex.split(command)
excludes = [w.split("=", 1)[1] for w in words if w.startswith("--exclude=")]
excludes += [words[i + 1] for i, w in enumerate(words) if w == "--exclude"]
assert sorted(excludes) == sorted(cwh.DEPLOY_EXCLUDES), f"excludes_match_deploy_script: {excludes}"
cases += 1

calls = [line for line in deploy.splitlines() if "python3" in line]
assert calls == ['if ! (cd "$REPO_ROOT" && python3 -I tools/check-website-hold.py); then'], f"deploy_checks_modes: {calls}"
cases += 1

expect("missing_hold_file_errors", {"index.html": page("")}, 2, hold=None)

out, err = io.StringIO(), io.StringIO()
with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
    code = cwh.main(["--site", str(REAL_SITE), "--skip-modes"])
assert code == 0, f"real_repo_passes: exit {code}\n{err.getvalue()}"
# A change that holds a file adds it here too, and the release that ships it
# removes it. Empty since 1.6.0 shipped the Remote Terminals page (#0840).
real = {e.raw for e in cwh.parse_hold((REAL_SITE / ".deploy-hold").read_text())}
expected = {"/drafts/", "/docs/cli/"}
assert real == expected, f"real_repo_passes: hold entries {real}"
cases += 1

print(f"OK: {cases} cases")
