# tools/

Developer-only utilities. Not part of the app bundle, not built by Xcode.
Unlike `scripts/` (release pipeline, restricted per `AGENTS.md`), this
directory holds ad-hoc developer tooling that doesn't need release-process
review.

## run-sparkle-update-vm.sh (#0715)

Tests that a Sparkle update keeps every Session and its running processes.
Builds two team-signed Beta packages (A, and B one build newer) on the host
with a test feed, then in a disposable Tart VM per mode (`relaunch`,
`onquit`) installs A, sets up Sessions through the CLI, has Sparkle update to
B through the #0714 hook and checks the result. Ends with
`CHECK SPARKLE: PASSED|FAILED|ERROR`. See `docs/ui-testing-vm.md`,
"Sparkle update runner (#0715)".

```bash
tools/run-sparkle-update-vm.sh --dry-run --ref issue/0696 --merge main
tools/run-sparkle-update-vm.sh --ref issue/0696 --merge main
```

Helpers: `vm-lib.zsh` (Tart lifecycle shared with `run-ui-tests-vm.sh`),
`vm-guest-sparkle.sh` (guest steps), `sparkle-test-key.swift` (throwaway
Ed25519 key in a file, never the Keychain; `selftest`),
`sparkle-update-check.py` (the checks; `sparkle-update-check-selftest.py`),
and `appcast-item-selftest.py` for `scripts/appcast-item.sh`'s test options.
`release-cleanup-selftest.py` checks that `scripts/release.sh` removes only its own
paths under `build/` (`scripts/release-cleanup.sh`, #0721).
`notary-auth-selftest.py` checks the shared notary login (`scripts/notary-auth.sh`, #1078)
with a fake `xcrun`, so it never contacts Apple.

## exit-lib.zsh (#1297)

One cleanup on every way out of a zsh script: at the end, after `fail`, `set -e` or a signal. `build.sh`
and the four runners source it. A script sets `EXIT_HANDLER=<function>` and no `EXIT`, `INT`, `TERM` or
`HUP` traps of its own. `group_start` and `group_end` run a build in a process group and end all of it.

```bash
python3 -I tools/exit-selftest.py self                   # that it cleans up after itself
python3 -I tools/exit-selftest.py build ui-vm loop-vm    # about five minutes
python3 -I tools/exit-selftest.py loop-beta              # about twenty minutes
```

`exit-selftest.py` interrupts copies of the real scripts in a temporary folder, with stand-ins for
`xcodebuild`, `tart` and Batty Beta. It builds nothing, uses no VM and touches nothing of the user's. Run
it after a change to one of these scripts.

## run-remote-loop-beta.sh (#1251)

Tests remote terminals on this Mac in about three minutes: the installed Batty Beta against a throwaway
Belfry test server, never the user's servers or Prod. Ends in `CHECK REMOTE-BETA: PASSED|FAILED|ERROR`.
See `docs/ui-testing-vm.md`, "The loop on this Mac", and `AGENTS.md` for who may run it.

## run-remote-loop-vm.sh (#1251)

Tests Batty Beta's remote terminals in a disposable Tart VM with no person: builds the app,
drives the embedded CLI against the stand-in Paired Server, and ends in
`build/remote-loop/<run-id>/result.json` and `CHECK REMOTE: PASSED|FAILED|ERROR`.
See `docs/ui-testing-vm.md`, "Remote loop runner (#1251)".

```bash
tools/run-remote-loop-vm.sh --if-needed          # after a merge
tools/run-remote-loop-vm.sh --scenario detach    # one scenario, alone
```

Helpers: `vm-lib.zsh`, `vm-guest-remote.sh` (guest steps), `remote-loop-scenarios.zsh` (the
scenarios with a real server, shared by both runners), `remote-loop-helper.py` (the relay and the
program in the remote terminals), `remote-loop-belfry.sh` (builds the Belfry server that runs in the guest,
kept by commit in `build/remote-loop/work/`), `remote-loop-check.py` (the
verdict; `remote-loop-check-selftest.py`, and `remote-loop-helper-selftest.py` for the helper) and `remote-loop-paths.txt` (what makes a run due).

## run-ui-tests-vm.sh

Runs `BattyUITests` inside a disposable Tart VM (#0412). UI tests never run
on this host — XCUITest's `testmanagerd` bootstraps `XCTAutomationSupport`
into every running GUI app it enumerates through Accessibility, not just the
app under test, and on 2026-09-12 that crashed the user's running Prod Batty
and killed 38 live Terminal Sessions (#0409). `./build.sh ui` delegates here.
See `docs/ui-testing-vm.md` for the golden image, the guest build steps, and
the first verified run.

```bash
tools/run-ui-tests-vm.sh                              # full BattyUITests suite
tools/run-ui-tests-vm.sh BattyUITests/SidebarTests    # one class
```

It exports a clean `git archive HEAD` of both this repo and the sibling
`../SlidingTabs` repo (a local path dependency of `BattyKit/Package.swift`)
into a fresh temp directory — never the live working copy — so **commit
first**. Results land in `build/ui-tests/<run-id>/`.

`ui-test-list.py` lists the tests the filters select, read from the exported source, and
`check-report.py --expected` compares them with the tests that finished (#1062). Their offline
checks (`fixtures/` holds the log of a run its time limit cut off):

```bash
python3 tools/ui-test-list-selftest.py
python3 tools/check-report-selftest.py
```

### Keeping recordings (#0448)

XCTest records every UI test but deletes the recording when the test passes.
`BATTY_UI_KEEP_RECORDINGS=1 tools/run-ui-tests-vm.sh ...` keeps them for passing
tests too (off by default; bundles grow to hundreds of MB), then
`export-ui-recordings.sh` turns the bundle into clips:

```bash
tools/export-ui-recordings.sh build/ui-tests/<run-id>/UITests.xcresult [out-dir]
# -> <Class>.<testMethod>.mp4 + <Class>.<testMethod>.poster.png per test
```

See `docs/ui-testing-vm.md` for how the switch works.

### View gallery screenshots (#0451)

`tools/run-ui-tests-vm.sh BattyUITests/ViewGalleryTests` attaches named PNGs of each
non-terminal view Pane; `export-ui-screenshots.sh` writes them out:

```bash
tools/export-ui-screenshots.sh build/ui-tests/<run-id>/UITests.xcresult [out-dir] [prefix]
# -> <run-id>/screenshots/gallery.<view>.<large|narrow>.<light|dark>.png
```

See `docs/ui-testing-vm.md` ("View gallery screenshots") for how the shots are produced.

## memsample.sh

A phys_footprint / graphics-region sampling harness for Batty (#0291, child
of the #0285 memory umbrella). It packages the proven, hand-run commands
from `issues/0285/investigation-live.md` so a before/after measurement is
one or two commands instead of copy-pasted one-liners.

No dependencies beyond stock macOS tools (`footprint`, `vmmap`, `ps`, `awk`,
`bash`). No `jq`, no Python required to run it (the script hand-builds its
own JSON; `python3 -c "import json; ..."` is only used above to *verify*
the output during harness development, not by the script itself). Runs
under macOS system bash 3.2 (`/bin/bash`), not just a Homebrew bash.

**Never reads `ps -o rss`.** The #0285 umbrella exists because RSS
under-reported real memory use by 29x and 7x on two different Batty
instances — it excludes compressed and swapped pages. Everything here reads
`phys_footprint` via `footprint -p -f bytes`. `-f bytes` (rather than the
default human-readable, 3-4-significant-figure table) is deliberate: the
rounded table can make an ~800 KB real change invisible and a rounding
artifact look like a ~1 MB phantom change. Every `*_bytes` field in the
sample output is byte-exact.

**"Threads" is a proxy, not a native thread count.** It's the count of
named `Stack ... thread N` detail lines vmmap reports, which
`issues/0285/investigation-live.md` (H4) established is 1:1 with live
threads on a healthy process. `stack_regions` is a different, larger number
(Stack + STACK GUARD + a few reserved/guard regions together, roughly 2x
the thread count) — read directly from footprint's own `stack` category
table rather than re-derived from vmmap, to avoid a region-counting bug a
naive regex is prone to (vmmap's trailing per-category summary table has
its own `Stack`/`STACK GUARD`/`Stack Guard` rows that a plain anchored grep
will also match).

**Every sample is schema-stamped, and `diff` refuses to cross schemas.**
`SCHEMA_VERSION` in the script bumps whenever a field is renamed, rescaled,
or removed (it went 1→2 when round 1 switched `*_kb` fields to `*_bytes`).
A `.kv`/`.json` sample records its `schema`; a sample from before that field
existed (round 1's KB-based output) has none at all. `diff` treats both
"missing `schema` key" and "different `schema` number" as a hard error, not
a warning — every field lookup `diff` performs dies loudly on a missing key
rather than defaulting to `0`. This exists because an earlier round diffed
a stale KB-schema sample against a fresh byte-schema sample of the *same
idle process* and printed a phantom **+1.4 GB** footprint delta at exit
code 0 — silently-defaulted deltas are exactly the false-signal class this
harness exists to prevent, so a schema mismatch (or any future field
rename) must fail loudly instead of quietly producing a wrong number.

### Resolving which process you're measuring

`pgrep Batty` is unreliable on some machines (returns nothing even with
Batty running) — this harness matches the full binary path instead, and
distinguishes release from beta explicitly:

- release: `/Applications/Batty.app/Contents/MacOS/Batty` (bundle id `co.sstools.Batty`)
- beta: `.../Batty Beta.app/Contents/MacOS/Batty Beta` (bundle id `co.sstools.Batty.beta`, from `Configuration/Beta.xcconfig`)

Every sample and invariant check prints its resolved target and full binary
path so mixing up release and beta samples (which would silently invalidate
a before/after comparison) is visible, not silent. `diff` also warns if the
two samples being compared have different `target` values.

```bash
tools/memsample.sh list                      # show every running Batty (release/beta), pid + binary path
tools/memsample.sh pid --target release      # resolve one pid, or error clearly if not found
```

`sample`/`invariants` also accept a raw `--pid N` instead of `--target`, for
sampling any process (useful for the owner-label self-diagnosis above, or
comparing against a non-Batty app). This works correctly even against a
process with zero children — `pgrep -P` exits 1 (not 0) when there are no
children to list, which used to kill the whole script silently under this
harness's `set -e -o pipefail`; that's reachable through the documented
`--pid` option on any non-Batty process, and through any Batty instance
with zero live Terminal Sessions (a fresh Beta launch before opening its
first Tab — exactly experiments (a) and (c)'s baseline sample).

### Taking a sample

```bash
tools/memsample.sh sample --target release --tag baseline
# ... do something ...
tools/memsample.sh sample --target release --tag after
```

Writes, under `tools/memsamples/` by default (`--dir DIR` to override; the
directory is gitignored — samples are local run data, not repo content):

- `<tag>.json` — one sample as a standalone JSON object (all sizes in `*_bytes`, byte-exact from `footprint -p -f bytes`).
- `<tag>.kv` — the same data as flat `key=value` lines, including `schema` and `binary` (what `diff` reads back; avoids needing `jq`/a JSON parser in the script itself).
- `<tag>.census.txt` — the geometry-class census (`vmmap | grep ... | sort | uniq -c`), for class-level diffing.
- `samples.jsonl` — every sample ever taken in that directory, appended one JSON object per line. Samples from different schema versions can coexist in this file (each line self-describes its own `schema`); `diff` just won't compare across them.

`TAG` must match `^[A-Za-z0-9._-]+$` — it becomes both a filename and a bare
JSON string value, so a `"` or a `/` in it would write invalid JSON or a
stray path; the harness rejects it up front instead.

`owner_label` (in the JSON/`.kv`) records which quoted IOSurface-owner
string the sample matched against — see "Resolving the surface owner"
below. If it's empty and `batty_iosurfaces` is `0`, the sample's stdout
output already printed the full observed-owner histogram; check that before
trusting anything else in the sample. `binary` records the full resolved
path, so `diff` can (and does) warn if two samples share a `target` label
but came from different binaries on disk.

Each sample also prints the three invariants (see below) and a human-readable
summary to stdout.

### Resolving the surface owner (release vs beta are NOT interchangeable here)

The quoted string on an IOSurface's `vmmap` line (`'Batty'`, `'RenderBox'`,
`'Electron Framework'`, ...) is the **creating image's name, not the
process name**. It reads `'Batty'` for the release build only because
libghostty is statically linked into Batty's own executable. The Beta
build's Ghostty code lives in a separate `Batty Beta.debug.dylib`
(`otool -L`/`nm` confirm the `CAMetalLayer` references and `GhosttyTerminal`
symbols live in the dylib, not the 40 KB Beta stub executable) — so its
surfaces are owned by `'Batty Beta.debug.dylib'` or `'Batty Beta'`, never
`'Batty'`.

The harness never hardcodes an owner string. It derives candidates from the
resolved binary's own basename (`Batty`, `Batty Beta`) plus a
`.debug.dylib`-suffixed variant, and sums matches across both. **If neither
candidate matches anything (`batty_iosurfaces` comes back `0`), the sample
output prints the full observed owner-label histogram** — every quoted
label actually seen, with counts — so the fix is visible immediately
instead of a silent, wrong zero:

```
  [FAIL] IOSurfaces owned by this binary = layers x 3 : 0 IOSurfaces matched owner candidates ('Batty Beta', 'Batty Beta.debug.dylib')
         Observed owner labels in this process (count, quoted label) -- pick the real one from here:
             93 Batty
              3 RenderBox
              1 CoreUI image IOSurface
```

If you ever see this, the process being sampled is not what `--target`
claims it is (or the Beta build's dylib name changed) — treat it as a
harness-configuration problem, not a memory finding.

**Row selection matches the geometry/owner tail, not the `SurfaceID:`
label, and `sample_pid` always calls `vmmap -wide` (#0299).** Elision is
**tty-width driven**: `vmmap` shortens an `IOSurface` row's detail column
— `SurfaceID: 0x109` becomes `...aceID: 0x109` — to fit the *controlling
terminal's* width once the owner label and an optional `, shared with
WindowServer[...]` suffix push the line long enough, but it does **not**
elide at all when its own stdout is a pipe or file (measured with `>file`,
`| grep`, `$(...)` capture, and a forced `$COLUMNS` — all zero elisions),
and `-wide` disables it outright at any width. This hits Beta specifically
in an interactive, narrow-enough terminal: `'Batty Beta.debug.dylib'`
(22 chars) is long enough to trigger it well before release's `'Batty'`
(5 chars) does, so a `SurfaceID:`-anchored match silently dropped exactly
the Beta, WindowServer-shared rows the invariants weigh most — before
`OWNER_HISTOGRAM` is even built, so the owner-label self-diagnosis above
never caught it. The harness's own `$(...)`-captured `vmmap` output was
therefore never affected by this bug (see the Relation section of #0299)
— but a person hand-running the hint one-liners elsewhere in this file
interactively could be.

The harness now matches on `^IOSurface ` plus the geometry + size +
quoted-owner tail (`[0-9]+x[0-9]+ \([A-Z0-9]+\) [0-9.]+[KMG]  '[^']*'`),
the same tail pattern the geometry-class census (below) already used —
**this tail survives further into narrow widths than `SurfaceID:` does,
but it is not immune either**: measured against a live Beta process (38
real surfaces, pty width swept via TIOCSWINSZ), `SurfaceID:` was already
down to 25/38 at 200-186 columns where the tail still read 38/38, but
both predicates degrade together below ~182 columns and collapse to 0-1
below ~150. These thresholds shift with owner-label length — the same
sweep against release (`'Batty'`, 5 chars) held the tail at 109/109 well
past where Beta's degraded, only giving way around ~176 — so treat them
as measured-for-this-process, not universal constants. If you hand-run
either one-liner interactively, pass `-wide` (or redirect to a file
first) rather than trusting the tail pattern alone at an unknown
terminal width. Run `tools/memsample.sh selftest` to check the
row-extraction logic against a fixture of captured `vmmap` lines
(including a truncated row) without needing a live process.

### Checking just the invariants

```bash
tools/memsample.sh invariants --target release
```

Prints, against a live pid, with actual numbers and the per-geometry
diagnostic table:

1. **IOSurface count owned by this binary == layers x 3** — `CAMetalLayer`'s default `maximumDrawableCount`. Exact equality; a real deviation.
2. **Surfaces shared with WindowServer, range `[layers, 2 x layers]`** — NOT exact equality. A 25-sample idle-process check (#0291 review round 1) found this oscillates on a ~1s timescale: one `CAMetalLayer` can briefly hold both a displayed front buffer and a committed-but-not-yet-retired one, so `layers` and `2 x layers` are both normal. The invariant is the range, and the harness prints a per-geometry `total` vs `ws` table alongside it — that table, not the scalar, is what makes a real deviation (as opposed to ordinary double-buffering) diagnosable. See the footnote in `issues/0285/investigation-live.md`.
3. **1040K grayscale-atlas region count == IOSurface count** — exact equality.

Invariants 1 and 3 have held exactly across every 25-sample idle-process run
taken so far (#0291 review rounds 1 and 2). Invariant 2's range has also
held every time, but **the split between `layers` and `layers + 1` is
itself unstable — don't expect a specific ratio, only the range**: three
independent 25-sample runs against the same idle release instance measured
13/12, 22/3, and 19/6 (`layers`/`layers + 1` counts). Only the
`[layers, 2 x layers]` bound is the invariant; the rate at which it sits at
one end or the other varies run to run and isn't itself meaningful. **A
harness that reports invariant 1 or 3 breaking, or invariant 2 falling
outside the range, is doing its job** — treat that as a finding to report,
never as a bug in the harness to paper over. If invariant 1 fails,
invariants 2 and 3 report `SKIP` rather than printing numbers computed from
an undefined `layers` value.

### Before/after diff

```bash
tools/memsample.sh diff baseline after
```

`diff` first checks that both samples carry the same `schema` and **dies**
if not (see the schema section above) — it never silently compares
incompatible field sets.

Reports, in order:

1. Sample metadata (timestamps, pids, targets, binaries) and a warning if
   the two samples are from different targets (release vs beta), different
   pids, or different binary paths under the same target label.
2. A metric-by-metric delta table: footprint, footprint peak, IOSurface,
   IOAccelerator, unmapped-graphics (each byte count + region count),
   threads, stack regions, live Terminal Session count, and the invariant
   inputs (`batty_iosurfaces`, `batty_windowserver_shared`,
   `atlas_1040k_count`, `layers`). **`batty_windowserver_shared` can move
   by ±1 (or more) between two samples of a completely idle process** —
   that's invariant 2's normal double-buffering oscillation (see above),
   not a memory change; the harness prints a reminder of this under the
   table.
3. **The geometry-class census diff** — a unified diff of the two
   `.census.txt` files. This is the part that matters most per
   `issues/0285/investigation-live.md`: a resize once showed a footprint
   delta of only +8 MB and an unchanged total surface count (93), while the
   class diff showed exactly what happened (820x962 66→60, a new 934x962
   class of 6 appeared). A tool that only diffs totals would have reported
   "nothing happened." Always check this section, not just the metric table.

## The four #0285 experiments

These are the umbrella's open questions (#0285 Notes / Description). Screen-
interaction steps (opening Tabs, calling `setSurfaceVisible`) can't be
scripted by this harness — it only samples a running process — so each
recipe below pairs a manual step with the sampling commands.

### (a) Atlas scaling — does opening a Tab grow the 1040K atlas by 3 (per-surface) or 0 (shared)? Gates #0287.

```bash
tools/memsample.sh sample --target beta --tag a-before
# manually: open exactly one new Tab in the Beta build
tools/memsample.sh sample --target beta --tag a-after
tools/memsample.sh diff a-before a-after
```

Look at `atlas_1040k_count` and `batty_iosurfaces` in the delta table: +3 on
each means per-surface ownership (confirms #0287's refactor won't reclaim
atlas memory); +0 means shared (refutes the premise, refactor is worth it).
The live data already found 93 atlases for 31 layers (exactly 3x), so +3 is
the predicted outcome — this experiment is the one-command falsification
test.

### (b) Occlusion reclaim — does `setSurfaceVisible(false)` drop the IOSurface region count? Decides #0288 vs #0293.

```bash
tools/memsample.sh sample --target beta --tag b-before
# manually / via debugger: call setSurfaceVisible(false) on a few Terminal Sessions
tools/memsample.sh sample --target beta --tag b-after
tools/memsample.sh diff b-before b-after
```

Watch `iosurface_regions` and `batty_iosurfaces`. A drop confirms #0288 is a
real reclaim (#0293 unnecessary). No drop means #0293's upstream ask (a real
GPU-resource release path) is the one that matters.

### (c) Teardown check — open 20 Tabs, close them, compare to baseline. #0289's outstanding acceptance test.

```bash
tools/memsample.sh sample --target beta --tag c-baseline
# manually: open 20 Tabs
tools/memsample.sh sample --target beta --tag c-opened
# manually: close all 20
tools/memsample.sh sample --target beta --tag c-closed
tools/memsample.sh diff c-baseline c-opened   # expect +60 batty_iosurfaces (20 layers x 3)
tools/memsample.sh diff c-baseline c-closed   # the real test: MUST return to baseline
```

If `c-closed` matches `c-baseline` on `batty_iosurfaces`/`iosurface_regions`
but not on `phys_footprint_bytes`, that points at "owned unmapped (graphics)"
accounting rather than a leak. If `batty_iosurfaces` stays elevated, teardown
is holding a `CAMetalLayer` past close (see #0289). Repeat the open/close
cycle 10x — a staircase in `batty_iosurfaces` across repeated `c-closed`-style
samples is the confirmation of a real leak versus a one-time accounting lag.

### (d) Content-driven vs frame-driven growth — `find /` vs `yes` for 10 min each.

```bash
tools/memsample.sh sample --target beta --tag d-idle
# manually: run `find / 2>/dev/null` in 2-3 panes for 10 minutes (novel content)
tools/memsample.sh sample --target beta --tag d-findslash
tools/memsample.sh diff d-idle d-findslash
# manually: stop, then run `yes` in 2-3 panes for 10 minutes (repeating content)
tools/memsample.sh sample --target beta --tag d-yes
tools/memsample.sh diff d-findslash d-yes
```

Atlas growth predicts `ioaccel_bytes`/`atlas_1040k_count` climbing for
`find /` and plateauing for `yes` (novel glyphs keep populating the atlas;
a small repeating buffer doesn't). A per-frame drawable leak predicts both
grow equally — watch `iosurface_regions` and `phys_footprint_bytes` for that
signature instead. This is also a case where the census diff matters:
watch whether new geometry classes appear or existing ones just grow their
count.

## Recommended target for driven experiments

Use `--target beta` (scheme `Batty (Beta)`, bundle id `co.sstools.Batty.beta`,
built with `SCHEME="Batty (Beta)" ./build.sh`) for experiments (a)-(d).
Its distinct bundle id means separate UserDefaults and workspace persistence,
so opening/closing 20 Tabs or driving Tab content doesn't touch the user's
release-instance sessions. Passive sampling (`sample`, `invariants`) of the
release instance is read-only and safe to run any time — just never target
it for the driven experiments.

## check-backgrounds.py

Checks the hosted background catalog against the files beside it (#0575): the
format and its limits (the "Make your own set" section of
`website/backgrounds.html`), unique `full` and `thumbnail` paths, relative URLs
that stay inside the catalog's folder (absolute `https` URLs are counted as
remote and skipped), that each local file exists and is the PNG or JPEG its
extension says, the app's size limits and the thumbnail's aspect ratio from the
file headers, and orphan files that `rsync` would publish. An image's optional
`description` must be one line of 1 to 300 characters without control or
invisible characters; the app would cut, clean or drop another one without a
word (#1238). Standard library only. A clean run prints one line, `OK: <sets> sets, <images> images, <files> files, <remote> remote`.

```bash
python3 -I tools/check-backgrounds.py website/backgrounds/catalog.json  # check
python3 -I tools/check-backgrounds-selftest.py                          # self-test
```

Run it before every website deploy; it must exit 0 (see "Background images" in
`website/README.md`).

## build-backgrounds-page.py

Writes the set grid and the example catalog into `website/backgrounds.html`
from `website/backgrounds/catalog.json` and
`website/examples/background-catalog.json`. It validates both with
`check-backgrounds.py`'s format rules (imported, not copied) and never opens
image files. Captions are titles only. The built-in catalog's URLs must be
relative, and each of its images needs a `description`, which the grid leaves
out.

```bash
python3 -I tools/build-backgrounds-page.py           # regenerate the page
python3 -I tools/build-backgrounds-page.py --check   # exit 1 if the page is out of date
python3 -I tools/build-backgrounds-page-selftest.py  # self-test
```

Only the text between the `<!-- BEGIN BACKGROUND SETS … -->` /
`<!-- END BACKGROUND SETS -->` and `<!-- BEGIN EXAMPLE CATALOG … -->` /
`<!-- END EXAMPLE CATALOG -->` comments is generated; edit the prose around
them by hand. `--check` also fails when the page's `og:image` isn't one of the
catalog's thumbnails. Run it before every website deploy.

## build-docs-page.py

Builds the Docs pages from their hand-written Markdown: the agent Docs page,
`website/docs/index.html` from `website/docs/index.md`, and the Remote Terminals
(Preview) page, `website/docs/remote-terminals.html` from
`website/docs/remote-terminals.md` (`PAGES` in the script; `--md`/`--html` build
one page). Each `<!-- generated:<name> -->` … `<!-- /generated -->`
region of the Markdown is first refreshed from `website/docs/snippets/<name>`
(written by `build-agent-snippets.sh`), then the Markdown is rendered as a small
subset (headings `#`-`###`, paragraphs, flat lists, fenced code, inline code,
bold, links) into a page with the site's header, footer and stylesheet. Any
other construct is an error. Only `index.md` has snippet markers. `--capabilities FILE`
checks every `batty …` command, flag and MCP tool name on `index.md` against
`batty capabilities --json`.

```bash
tools/build-agent-snippets.sh                        # first, when the snippets changed
python3 -I tools/build-docs-page.py                  # regenerate index.md's blocks and index.html
python3 -I tools/build-docs-page.py --check          # exit 1 if either file is out of date
python3 -I tools/build-docs-page.py --check --capabilities caps.json  # caps.json from `batty capabilities --json`
python3 -I tools/build-docs-page-selftest.py         # self-test
```

`website/.deploy-hold` holds `remote-terminals.md` and `.html` back until 1.6.0.

## build-site-index.py

Generates `website/sitemap.xml` (every `.html` page not held by
`website/.deploy-hold`, `lastmod` from its last git commit, or today when
uncommitted), `website/llms.txt` (llmstxt.org index of the agent docs, skill zip
when committed, the newest DMG from `appcast.xml`, changelog and GitHub; every
site link must exist) and `website/llms-full.txt` (`docs/index.md` and
`docs/cli/index.md` with relative links made absolute). `llms.txt` and
`llms-full.txt` leave out any of their sources that `.deploy-hold` holds, as the
sitemap does, so `docs/remote-terminals.md` joins them when its hold entry goes. `website/robots.txt` is
hand-written.

```bash
python3 -I tools/build-site-index.py                  # regenerate the three files
python3 -I tools/build-site-index.py --check          # exit 1 if any is stale or a link is broken
python3 -I tools/build-site-index-selftest.py         # self-test
```

## build-agent-downloads.py

Release-day packaging of the bundled `batty-cli` skill and the public Claude Code
plugin marketplace. It writes `website/docs/skill/batty-cli-skill-<version>.zip`
and `batty-cli-skill-latest.zip` (identical, stored, fixed 1980 timestamps, so a
re-run gives the same bytes), then runs the `BattyAgentPackages` Swift target to
render the marketplace repo contents into the gitignored `build/claude-marketplace/`.
The plugin tree comes from `AgentPluginTree`, the same renderer `batty agent install`
stages, with bare `batty` in place of the app-bundle path. `--version` defaults to
`MARKETING_VERSION`. It never deploys and never runs git.

```bash
python3 -I tools/build-agent-downloads.py                    # zips + build/claude-marketplace/
python3 -I tools/build-agent-downloads.py --check            # exit 1 if the committed zips drifted
python3 -I tools/build-agent-downloads.py --version 1.5.0 --skill-out /tmp/s --marketplace-out /tmp/m
python3 -I tools/build-agent-downloads-selftest.py           # self-test
```

`tools/sync-claude-marketplace.sh <clone> [--version X.Y.Z] [--from DIR] [--dry-run]`
regenerates the marketplace (`--no-skill`, so `website/` is untouched; `--from` syncs an
already generated tree instead) and copies it into a local clone of the marketplace repo
(`AgentPluginTree.publicRepository`). It writes only the managed paths `.claude-plugin/`,
`batty/` and `README.md`; `rsync --delete` runs inside the two managed folders only, so
`.git`, `LICENSE` and anything else in the clone are never touched. Before writing it
refuses (exit 2, nothing changed) a target that is not the top level of a git repo, any
checkout or worktree of this repo (same `git rev-parse --git-common-dir`), a symlinked
managed path, a `marketplace.json` naming another marketplace, and a non-empty folder
with no `.claude-plugin/marketplace.json` (`.git`, `LICENSE`, `README.md`, `.gitignore`
and `.gitattributes` don't count). `--dry-run` runs those checks and writes nothing. It
runs `claude plugin validate` when `claude` is on `PATH`, and prints the
`git add`/`commit`/`tag`/`push` commands for the user. It never commits or pushes.

```bash
python3 -I tools/sync-claude-marketplace-selftest.py    # self-test, scratch repos only
```

## check-website-hold.py

Fails when a deployable website page links a path held back by `website/.deploy-hold` (#0681). It scans top-level `website/*.html`, plus `sitemap.xml` and `robots.txt` when present, resolving relative, root-relative and `https://batty.sstools.co/` links. The hold file is rsync `--exclude-from` format: entries anchored with a leading `/`, a trailing `/` for a directory, no wildcards or `+`/`-` prefixes.

It also fails when a file that the deploy sends isn't readable by everyone, or a folder isn't readable and searchable by everyone, and prints the `chmod` command for each (#1294). rsync keeps modes, so such a file answers 403 on the server. Held and excluded files aren't checked. A checkout made with umask 077 is private throughout, so the self-tests pass `--skip-modes` for the real `website/`; never use it before a deploy.

Exit 0 when clean, 1 when a page links a held path or a mode is too private, 2 when the hold file is missing or malformed. Run it before every website deploy (see `website/README.md` "Deployment").

```bash
python3 -I tools/check-website-hold.py
python3 -I tools/check-website-hold-selftest.py
```

## demo/ (#0505, #0802)

`tools/demo/make-demos.sh all` regenerates the three featured website demo clips
(`01-splits`, `02-projects`, `03-agents`) end to end: it records
`BattyUITests/DemoSceneTests` in the Tart VM (`BATTY_UI_DEMO=1
tools/run-ui-tests-vm.sh`, which sets the clone's display to 1920x1080, runs
`tools/demo/guest-setup.sh` and keeps the recordings), exports the recordings and cue
sheets from the xcresult, cuts each with `tools/demo/DemoCut` (trim, speed ramps, zoom
punch-ins, overlays from `tools/demo/overlays/NN-*.json`, H.264 MP4 plus a poster) and
checks that there are 3 clips, each 20-30 s and under 12 MiB. The guest setup creates the
dependency-free `~/Developer/acme-web` app (`npm run dev`, `npm test`) and the
`~/Developer/demo/notes` repo, installs Node LTS into `~/.local/node`, an empty
`~/.claude` so Settings detects an agent host, and `tools/demo/agent-standin.sh` as
`agent`, a plain script that plays a coding agent in clip 03 by running `batty` CLI calls.
Output is `build/demo/<run-id>/` (gitignored); `make-demos.sh stage <run-id>` copies a
set into `website/demo/` (also gitignored) and removes clip files that are no longer in
the set. It never deploys. Commit before recording: the VM tests `git archive HEAD`.
Each stage re-runs alone (`record 02`, `export <run-id>`, `cut <run-id>`, `check <run-id>`).

### make-hero.sh (#1031)

`tools/demo/make-hero.sh record` retakes the website and README screenshot: it runs
`BattyUITests/DemoSceneTests/testHeroShot` in the Tart VM, exports the frames to
`build/demo/hero-<run-id>/` and makes a contact sheet and page-size previews. Run it from a
tree with the app code the shot must show (the release branch), after committing. The scene
opens six Projects, two scripted agent Panes (`hero-agent.sh`), System Metrics with a bounded
real load (`hero-load.mjs`) and the Golden Gate background, and takes frames with the
symbols-only Sidebar, with names, and in a narrow Window for phones. `make-demos.sh` never runs
it. `make-hero.sh build <icons.png> <names.png> <phone.png> [out-dir]` writes the two page images, the phone
image and the 1280x640 social card with `hero-images.swift`, which only scales, crops and rounds the
corners. It never deploys.

## build-agent-snippets.sh

Regenerates `website/docs/snippets/`, the per-host MCP config snippets (Claude Code, Codex, Cursor, OpenCode) and the global-instructions prompt, from the same renderer `batty agent install` uses (`AgentMCPConfigSnippets`). The folder is generator-owned: files it does not produce are removed. `--check` writes nothing and exits 1 when the committed files differ. `AgentMCPConfigSnippetsSiteTests` fails until the script is re-run after a change to the entry builders, `CodexConfigBlock` or `AgentGlobalInstructionsPrompt`.

## build-cli-reference.py

Renders `website/docs/cli/index.md` and `website/docs/cli/index.html` from `website/docs/cli/capabilities.json`, the `batty capabilities --json` output. Three modes:

- default: render both pages from the committed JSON;
- `--check`: write nothing, exit 1 when a page differs (never builds Swift);
- `--refresh-json` first replaces the JSON with the CLI's own stdout, byte for byte. With `--cli-version X.Y.Z` it runs `swift run` on the `batty` target without `-DBATTY_VARIANT_BETA`, which is the Prod CLI with `FeatureFlags.shipping(.prod)` (never a Beta build), in its own scratch path, `BattyKit/.build/cli-reference`, so it never forces a rebuild of `BattyKit/.build`; that binary reports `"unknown"`, and the script stamps the given version on that one line. `CapabilitiesReferenceSiteTests` builds its expected payload from the same `FeatureFlags.shipping(.prod)`. With `--cli PATH` (the installed release build, at release time) the output is kept verbatim and `--cli-version` is refused.

`CapabilitiesReferenceSiteTests` fails until the JSON is refreshed after any change to a verb's name, abstract, aliases, schema or annotations. `build-cli-reference-selftest.py` covers the script offline.

## collect-beta-diagnostics.sh (#0842)

```
tools/collect-beta-diagnostics.sh [--last 2h] [--out ~/Gibson/Batty/diagnostics] [--app "/Applications/Batty Beta.app"] [--belfry-app "/Applications/Belfry Beta.app"]
```

Collects Batty Beta and Belfry Beta diagnostics (versions and signatures, the Beta-subsystem unified log, Beta crash reports, Beta LaunchAgent state, `status --json`, the gateway `--self-check`, paired-server metadata) into one redacted `batty-beta-diagnostics-<yyyymmdd-hhmmss>.tar.gz` with a `MANIFEST.txt`. Beta only: it refuses a non-Beta `--app` or `--belfry-app` and reads no Prod bundle id, subsystem, LaunchAgent label or folder. It only reads.

The redaction, paired-server extraction, crash-report filter and log predicate live in `collect-beta-diagnostics.py` (run with `python3 -I`), which must sit beside the script. Selftest: `python3 -I tools/collect-beta-diagnostics-selftest.py` (stubs `log`, `launchctl`, `codesign`, `batty-beta` and `belfry-beta`; never queries the host). User-facing README: `docs/beta-diagnostics.md`.

## unit-targets.py and unit-test-list.py (#1375)

`unit-targets.py` knows the unit test targets of BattyKit. `build.sh unit` gives it the filters and gets the scheme to use, the targets in it and the values for `-only-testing`. `xcodebuild` builds all testables of a scheme, so filters that are all in one target use the scheme named like that target; otherwise it is `BattyKit Unit Tests`. A filter that names no suite or test, or a suite that is in two targets, is an error before the build. So is a target that is missing in the scheme, in `BattyKit/Tests` or in `BattyKit/Package.swift`. After the run, `check-report.py --must-run` reports `CHECK UNIT: ERROR (no tests ran in <target or filter>)` for a filter that matched no test, or, without filters, for a target without a result. That catches what the text search can't see, such as a nested suite without its outer one.

`unit-test-list.py <bundle.xcresult>` prints one line for each test of a run, without its target. Compare the lists of two `./build.sh unit --full` runs to prove that moving tests lost none:

```bash
python3 -I tools/unit-test-list.py build/checks/unit-<before>.xcresult > before.txt
python3 -I tools/unit-test-list.py build/checks/unit-<after>.xcresult | diff before.txt -
python3 -I tools/unit-targets-selftest.py      # also checks the schemes and symbol lists of this checkout
python3 -I tools/unit-test-list-selftest.py
```

## unit-processes.py (#1375)

With `BATTY_UNIT_PROCESSES=<n>` above 1, `build.sh unit` without a filter calls it to build the tests once and run their targets in several test processes at once. The default is 1, and then it isn't used. The last process gets `-skip-testing` for what the others were given and runs everything else, so a target or suite that nobody listed still runs. The logs are put together, and the result bundles merged, for `check-report.py`.

`unit-target-times.txt` has the seconds of each target, for the balance only. A line with suites takes them out of a target that is too long for one process. When the times that a run prints (`==> 4 processes took …`) drift apart, copy new ones from the `unit-processes:` lines at the end of a log.

```bash
python3 tools/unit-processes.py --plan --processes 4 --targets A,B     # who would run what
python3 -I tools/unit-processes-selftest.py                            # stand-ins, builds nothing
```

## unit-watch.py (#1220)

`build.sh` runs it beside `xcodebuild test` in the `unit` stage. When the CPU time of this run's own test process hasn't grown for 90 s, it takes a `sample`. If that shows a suspended process, which an open macOS permission dialog can cause, it ends the run, and `check-report.py` reports `CHECK UNIT: ERROR` with exit code 2. If the process is only idle, the run goes on and the 10-minute allowance applies. The sample is kept in `build/checks/kept/stalled-<run>/`.

`python3 tools/unit-watch-selftest.py` covers the logic and samples two small programs that it starts itself (about 5 s). `python3 tools/check-report-selftest.py` covers the report.

A new test target needs a folder in `BattyKit/Tests` with a `TestSupport.swift` and a guard test, a `.testTarget` in `Package.swift`, a scheme of its own and an entry in `BattyKit Unit Tests`, `Batty (Beta)` and `Batty (Prod)`, and three lines in `unit-keep-symbols.txt`. The guard test of a target that uses `BattyKit` expects no problem from `KitTestProcessGuards`, of any other from `TestProcessGuards`. Write it before you run the target.

`unit-keep-symbols.txt` lists the local symbols that each unit test binary keeps (#1321), three patterns for each test target: test functions, helpers and their async parts, so that a sample and a printed stack still name them. Patterns only, no comments: the linker reads the file.
