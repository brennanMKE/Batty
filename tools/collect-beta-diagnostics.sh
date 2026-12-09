#!/bin/bash
# collect-beta-diagnostics.sh
#
# Collects Batty Beta (and Belfry Beta) diagnostics into one redacted
# .tar.gz for an agent to debug a bug (#0842). Beta only: it never reads
# Prod data, and it only reads: it starts, stops or changes nothing.
# See docs/beta-diagnostics.md.

set -euo pipefail
umask 077

usage() {
    cat <<'EOF'
usage: collect-beta-diagnostics.sh [--last <30m|2h|1d>] [--out <dir>] [--app <path>] [--belfry-app <path>]

  --last        how far back to collect (default 2h)
  --out         folder for the archive (default ~/Gibson/Batty/diagnostics)
  --app         Batty Beta.app (default /Applications/Batty Beta.app)
  --belfry-app  Belfry Beta.app (default /Applications/Belfry Beta.app)
EOF
}

die_usage() {
    echo "collect-beta-diagnostics: $1" >&2
    usage >&2
    exit 2
}

last="2h"
out="$HOME/Gibson/Batty/diagnostics"
app="/Applications/Batty Beta.app"
belfry_app="/Applications/Belfry Beta.app"

while [ $# -gt 0 ]; do
    case "$1" in
        --last) [ $# -ge 2 ] || die_usage "--last needs a value"; last="$2"; shift 2 ;;
        --out) [ $# -ge 2 ] || die_usage "--out needs a value"; out="$2"; shift 2 ;;
        --app) [ $# -ge 2 ] || die_usage "--app needs a value"; app="${2%/}"; shift 2 ;;
        --belfry-app) [ $# -ge 2 ] || die_usage "--belfry-app needs a value"; belfry_app="${2%/}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die_usage "unknown option: $1" ;;
    esac
done

if ! [[ "$last" =~ ^[0-9]+[mhd]$ ]]; then
    die_usage "bad --last value: $last (use e.g. 30m, 2h, 1d)"
fi

here="$(cd "$(dirname "$0")" && pwd)"
helper_py="$here/collect-beta-diagnostics.py"
if ! python3 -I -c 'pass' >/dev/null 2>&1 || [ ! -f "$helper_py" ]; then
    echo "collect-beta-diagnostics: python3 and $helper_py are required to redact the archive; nothing was written" >&2
    exit 2
fi
helper() { python3 -I "$helper_py" "$@"; }

require_beta_bundle() {
    local bundle="$1" expected="$2" label="$3" bundle_id
    [ -f "$bundle/Contents/Info.plist" ] || return 0
    bundle_id="$(plutil -extract CFBundleIdentifier raw "$bundle/Contents/Info.plist" 2>/dev/null || true)"
    if [ -n "$bundle_id" ] && [ "$bundle_id" != "$expected" ]; then
        echo "collect-beta-diagnostics: $bundle is $bundle_id, not $label; refusing (Beta only)" >&2
        exit 2
    fi
}
require_beta_bundle "$app" co.sstools.Batty.beta "Batty Beta"
require_beta_bundle "$belfry_app" co.sstools.Belfry.beta "Belfry Beta"

timeout_default=600
timeout_short=20
timeout_selfcheck=30

staging="$(mktemp -d "${TMPDIR:-/tmp}/batty-beta-diag.XXXXXX")"
records="$staging.records"
trap 'rm -rf "$staging" "$records"' EXIT
: > "$records"

note() { helper record --records "$records" --name "$1" --status "$2" --source "$3" --reason "${4:-}"; }

# 1. versions.txt
{
    echo "== macOS"
    sw_vers 2>&1 || echo "sw_vers failed"
    for bundle in "$app" "$belfry_app"; do
        echo "== $bundle"
        if [ -f "$bundle/Contents/Info.plist" ]; then
            for key in CFBundleShortVersionString CFBundleVersion CFBundleIdentifier; do
                echo "$key: $(plutil -extract "$key" raw "$bundle/Contents/Info.plist" 2>/dev/null || echo '?')"
            done
        else
            echo "not present"
        fi
    done
    echo "== collector revision"
    git -C "$here" rev-parse --short HEAD 2>/dev/null || echo "not a git checkout"
} > "$staging/versions.txt" 2>&1
note versions.txt ok "sw_vers, plutil"

# 2. binaries.txt
describe_binary() {
    local path="$1"
    echo "== $path"
    if [ ! -f "$path" ]; then
        echo "not present"
        return
    fi
    echo "size: $(stat -f %z "$path")"
    codesign -dv --verbose=3 "$path" 2>&1 | grep -E '^(Identifier|CDHash|TeamIdentifier|Signed Time|Timestamp)=' || echo "codesign: no signature details"
}
{
    for name in BattyGateway BattyHost BattyBroker batty; do
        describe_binary "$app/Contents/Resources/bin/$name"
    done
    if [ -d "$belfry_app" ]; then
        describe_binary "$belfry_app/Contents/MacOS/Belfry Beta"
        found=0
        while IFS= read -r host; do
            found=1
            describe_binary "$host"
        done < <(find "$belfry_app" -name belfry-host -type f 2>/dev/null)
        [ "$found" = 1 ] || echo "== belfry-host: not present"
    else
        echo "== $belfry_app: not present"
    fi
} > "$staging/binaries.txt" 2>&1
if [ -d "$app" ]; then
    note binaries.txt ok "stat, codesign -dvvv"
else
    note binaries.txt skipped "stat, codesign -dvvv" "not present: $app"
fi

# 3. unified-log.ndjson
pred="$(helper predicate --app "$app" --belfry-app "$belfry_app")"
helper run --timeout "$timeout_default" --stdout "$staging/unified-log.ndjson" --records "$records" \
    --name unified-log.ndjson --source "log show --last $last" \
    -- log show --last "$last" --info --debug --style ndjson --predicate "$pred" || true

# 4. crash-reports/
helper crash-reports --dir "$HOME/Library/Logs/DiagnosticReports" --last "$last" \
    --dest "$staging/crash-reports" --records "$records" --marker "$app" --marker "$belfry_app" \
    || note crash-reports failed DiagnosticReports "helper failed"

# 5. launchd/
mkdir -p "$staging/launchd"
labels="co.sstools.Batty.beta.broker
co.sstools.Batty.beta.host
co.sstools.Batty.beta.gateway"
if listed="$(launchctl list 2>/dev/null)"; then
    extra="$(printf '%s\n' "$listed" | awk '{print $NF}' | grep -E '^co\.sstools\.(Batty|Belfry)\.beta(\.|$)' || true)"
    labels="$(printf '%s\n%s\n' "$labels" "$extra" | grep -v '^$' | sort -u)"
fi
uid="$(id -u)"
while IFS= read -r label; do
    [ -n "$label" ] || continue
    case "$label" in
        co.sstools.Batty.beta|co.sstools.Batty.beta.*|co.sstools.Belfry.beta|co.sstools.Belfry.beta.*) ;;
        *) continue ;;
    esac
    dest="$staging/launchd/$label.txt"
    if printed="$(launchctl print "gui/$uid/$label" 2>&1)"; then
        printf '%s\n' "$printed" | helper strip-launchd-env > "$dest"
        note "launchd/$label.txt" ok "launchctl print"
    elif grep -q "Could not find service" <<< "$printed"; then
        note "launchd/$label.txt" skipped "launchctl print" "not loaded"
    else
        note "launchd/$label.txt" failed "launchctl print" "launchctl print failed"
    fi
done <<< "$labels"

# 6. batty-status.json
if [ -x "$app/Contents/Resources/bin/batty" ]; then
    helper run --timeout "$timeout_short" --stdout "$staging/batty-status.json" --records "$records" \
        --name batty-status.json --source "bundled batty status --json" --keep-nonzero \
        -- "$app/Contents/Resources/bin/batty" status --json || true
elif command -v batty-beta >/dev/null 2>&1; then
    helper run --timeout "$timeout_short" --stdout "$staging/batty-status.json" --records "$records" \
        --name batty-status.json --source "batty-beta status --json" --keep-nonzero \
        -- batty-beta status --json || true
else
    note batty-status.json skipped "batty status --json" "no Beta CLI found"
fi

# 7. gateway-self-check.json
gateway="$app/Contents/Resources/bin/BattyGateway"
if [ -x "$gateway" ]; then
    helper run --timeout "$timeout_selfcheck" --stdout "$staging/gateway-self-check.json" --records "$records" \
        --name gateway-self-check.json --source "BattyGateway --self-check" --keep-nonzero \
        -- "$gateway" --self-check || true
else
    note gateway-self-check.json skipped "BattyGateway --self-check" "not present (this Beta predates BattyGateway)"
fi

# 8. belfry-status.json
if command -v belfry-beta >/dev/null 2>&1; then
    rc=0
    helper run --timeout "$timeout_short" --stdout "$staging/belfry-status.json" --records "$records" \
        --name belfry-status.json --source "belfry-beta status --json" --keep-nonzero \
        -- belfry-beta status --json || rc=$?
    if [ "$rc" = 64 ] || [ "$rc" = 2 ]; then
        helper run --timeout "$timeout_short" --stdout "$staging/belfry-status.json" --records "$records" \
            --name belfry-status.json --source "belfry-beta diagnostics --json" --keep-nonzero \
            -- belfry-beta diagnostics --json || true
    fi
else
    note belfry-status.json skipped "belfry-beta status --json" "not present"
fi

# 9. paired-servers.json (fields extracted by name; neither file is copied)
helper paired-servers --folder "$HOME/Library/Application Support/co.sstools.Batty.beta/Belfry" \
    --out "$staging/paired-servers.json" --records "$records" \
    || note paired-servers.json failed "paired-servers extract" "helper failed"

# 10. redact everything and write MANIFEST.txt
helper finalize --staging "$staging" --records "$records" \
    --header "window: --last $last" \
    --header "app: $app" \
    --header "belfry app: $belfry_app" \
    --header "revision: $(git -C "$here" rev-parse --short HEAD 2>/dev/null || echo unknown)"

# 11. archive
mkdir -p "$out"
archive="$out/batty-beta-diagnostics-$(date +%Y%m%d-%H%M%S).tar.gz"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$staging" .
chmod 600 "$archive"
echo "$archive"
