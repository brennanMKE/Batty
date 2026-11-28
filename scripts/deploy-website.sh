#!/usr/bin/env zsh
# Push the website/ tree to photon:/var/www/vhosts/batty.sstools.co/, which
# serves https://batty.sstools.co/ (target set in scripts/website-target.sh).
# User-run, or run with the user's go-ahead each time. Run -n first and read
# the list.
#
# Usage: deploy-website.sh [-n|--dry-run] [--dest <rsync-destination>] [-h]
#   -n, --dry-run   rsync -n: list what would be sent, change nothing
#   --dest DEST     rsync destination instead of the photon target
#                   (host:path, or a local directory)
#
# Runs tools/check-website-hold.py first and stops if it fails. Paths in
# website/.deploy-hold, every README.md and .deploy-hold itself are never
# sent. No env vars: ssh options come from ~/.ssh/config.
#
# No rsync --delete: the server holds files that exist only there (older
# DMGs, catalog images), so a file removed from website/ must be removed on
# the server by hand. Excludes .DS_Store and editor cruft.
#
# Run after a release pipeline completes and after appcast.xml has been
# regenerated for the new <item>. Does NOT bump versions, sign, notarize,
# or tag — those are separate scripts.

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
REPO_ROOT="${SCRIPT_DIR:h}"
SITE_DIR="$REPO_ROOT/website"
source "$SCRIPT_DIR/website-target.sh"

DRY_RUN=0
DEST="$BATTY_WEBSITE_HOST:$BATTY_WEBSITE_PATH/"

usage() {
    print -u2 "usage: deploy-website.sh [-n|--dry-run] [--dest <rsync-destination>] [-h]"
}

while (( $# )); do
    case "$1" in
        -n|--dry-run) DRY_RUN=1 ;;
        --dest)
            if (( $# < 2 )) || [[ -z "$2" ]]; then
                usage; exit 2
            fi
            DEST="$2"; shift ;;
        -h|--help)
            sed -n '2,/^set -euo/p' "$0" | sed '/^set -euo/d' | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) print -u2 "deploy-website: unknown argument $1"; usage; exit 2 ;;
    esac
    shift
done

# --- Preflight ---------------------------------------------------------------

if [[ ! -d "$SITE_DIR" ]]; then
    print -u2 "error: $SITE_DIR does not exist; nothing to deploy"
    exit 1
fi

if [[ ! -f "$SITE_DIR/index.html" ]]; then
    print -u2 "error: $SITE_DIR/index.html missing — bail before pushing a broken site"
    exit 1
fi

if [[ ! -f "$SITE_DIR/appcast.xml" ]]; then
    print -u2 "warning: $SITE_DIR/appcast.xml is missing — Sparkle clients will 404 on update checks"
fi

[[ -f "$SITE_DIR/.deploy-hold" ]] || { print -u2 "error: $SITE_DIR/.deploy-hold missing; nothing deployed"; exit 1; }

if ! (cd "$REPO_ROOT" && python3 -I tools/check-website-hold.py); then
    print -u2 "error: tools/check-website-hold.py failed; nothing deployed"
    exit 1
fi

# --- Deploy ------------------------------------------------------------------

print "==> Deploying website to $DEST"
print "    Source: $SITE_DIR/"
(( DRY_RUN )) && print "    DRY RUN (rsync -n): nothing is changed"

# rsync creates files but not the leaf directory; fail loudly on a mistyped path.
if [[ "$DEST" == *:* ]]; then
    dest_host="${DEST%%:*}"
    dest_path="${DEST#*:}"
    if ! ssh "$dest_host" "test -d \"$dest_path\""; then
        print -u2 "error: remote directory $dest_path does not exist on $dest_host"
        print -u2 "       ssh in and create it, then re-run"
        exit 1
    fi
elif [[ ! -d "$DEST" ]]; then
    print -u2 "error: directory $DEST does not exist"
    exit 1
fi

dry_flag=()
(( DRY_RUN )) && dry_flag=(-n)

rsync -avz "${dry_flag[@]}" \
    --exclude-from="$SITE_DIR/.deploy-hold" --exclude=README.md --exclude=.deploy-hold \
    --exclude '.DS_Store' --exclude '*.swp' --exclude '*.bak' \
    "$SITE_DIR/" "$DEST"

if (( DRY_RUN )); then
    print "==> Dry run only. Read the list: no held path, no README.md."
else
    print "==> Done. Verify https://batty.sstools.co/ in a browser, and run the"
    print "    post-deploy curl -sI checks in website/README.md \"Deployment\"."
fi
