# Collecting Batty Beta diagnostics

When something goes wrong in Batty Beta (remote terminals especially), run this right after the bug, before quitting or relaunching anything:

```
~/Developer/brennanMKE/Batty/tools/collect-beta-diagnostics.sh
```

It prints the path of a new `batty-beta-diagnostics-<date>-<time>.tar.gz` in `~/Gibson/Batty/diagnostics/`. Give that file to the agent with one line about what you were doing and roughly when.

Options:

- `--last 30m|2h|1d`: how far back to collect (default 2 hours). Widen it if the bug was earlier.
- `--out <folder>`: where to write the archive.
- `--app <path to Batty Beta.app>`: a Beta installed somewhere other than `/Applications`.
- `--belfry-app <path to Belfry Beta.app>`: the same for Belfry Beta.

Both refuse a Prod app.

The script needs `collect-beta-diagnostics.py` in the same folder.

## What it collects

Batty Beta and Belfry Beta only:

- app and helper versions and code signatures;
- the unified log for the Beta subsystems;
- Batty Beta and Belfry Beta crash and hang reports from the window;
- the Beta LaunchAgents' state (environment omitted);
- `batty-beta status`;
- the Remote Terminals helper's self-check;
- `belfry-beta status`, if installed;
- for each paired server, only its name, hosts, ports, last working address and an 8-character pin prefix.

`MANIFEST.txt` inside lists every file and every step that was skipped and why.

## What it never collects

- Anything from Batty or Belfry (Prod).
- `device.key` or any private key.
- Tokens, pairing codes or full pins. A redaction pass replaces anything that looks like one.
- Terminal output or scrollback, Session content, environment variables.

It only reads. It doesn't start, stop or change Batty, its helpers or its LaunchAgents.

## Logs fade

macOS keeps only notice-level and higher lines, and only for a while, so run it soon after the bug. If an agent asks for a full log archive, `sudo log collect --last 1h --output ~/Gibson/Batty/batty.logarchive` captures everything (all apps, larger, and with more personal data). Attach it only if you choose to.

Needs `python3` (Xcode or the Command Line Tools). Without it the script stops before writing anything, because it can't redact.
