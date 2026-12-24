#!/bin/zsh
# remote-loop-belfry.sh — builds the Belfry whose `test-server` the remote loop
# uses (#1251), in the VM and on this Mac, and keeps it by commit:
#
#   tools/remote-loop-belfry.sh [<commit-ish>]     default: main
#
# Belfry's checkout (next to Batty's main checkout, or $BELFRY_REPO) is only
# read, through `git archive`. Nothing is run here.
# The last line printed is the folder with `belfry-beta`, `belfry-host-beta` and
# `remote-loop-holder` (tools/remote-loop-holder, a second device made with Belfry's
# client library): build/remote-loop/work/belfry-<commit>/.
# Exit 0, or 1 with one line on stderr that says why.

set -uo pipefail
setopt extended_glob

REPO="${0:A:h:h}"
WORK="$REPO/build/remote-loop/work"
HOLDER="$REPO/tools/remote-loop-holder"
fail() { print -r -- "$*" >&2; exit 1; }

# A worktree's parent isn't the folder that holds the other repos.
main_checkout="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)" || fail "not a git checkout: $REPO"
BELFRY_REPO="${BELFRY_REPO:-${main_checkout:h:h}/Belfry}"
SHA="$(git -C "$BELFRY_REPO" rev-parse --verify --quiet "${1:-main}^{commit}")" || fail "Belfry has no commit ${1:-main} in $BELFRY_REPO"
OUT="$WORK/belfry-$SHA"
if [[ -x "$OUT/belfry-beta" && -x "$OUT/belfry-host-beta" && -x "$OUT/remote-loop-holder" ]] && cmp -s "$HOLDER/main.swift" "$OUT/holder.swift"; then
  print -r -- "$OUT"
  exit 0
fi

mkdir -p "$WORK"
BUILD="$(mktemp -d "$WORK/belfry-build.XXXXXX")" || fail "mktemp in $WORK"
trap 'rm -rf "$BUILD"' EXIT
trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP

# A fresh folder each time: archived files carry the commit's date, which an
# incremental build could take for unchanged.
mkdir "$BUILD/src" "$BUILD/out"
git -C "$BELFRY_REPO" archive "$SHA" -- Package.swift Package.resolved Sources Tests | tar -x -C "$BUILD/src" || fail "git archive of Belfry $SHA"
log="$WORK/belfry-build-${SHA[1,10]}.log"
print -r -- "==> Building Belfry ${SHA[1,10]} (log: $log)"
: > "$log"
# One at a time: of several --product options, `swift build` takes only the last.
for product in belfry-host-beta belfry-beta; do
  swift build --package-path "$BUILD/src" -c release --product $product >> "$log" 2>&1 || fail "the Belfry build failed ($log)"
done
# Its versions are Belfry's own.
mkdir "$BUILD/holder"
cp "$HOLDER"/{Package,main}.swift "$BUILD/src/Package.resolved" "$BUILD/holder/" || fail "copying $HOLDER"
swift build --package-path "$BUILD/holder" -c release >> "$log" 2>&1 || fail "the build of remote-loop-holder failed ($log)"
cp "$(swift build --package-path "$BUILD/holder" -c release --show-bin-path 2>/dev/null)/remote-loop-holder" "$BUILD/out/" && cp "$HOLDER/main.swift" "$BUILD/out/holder.swift" || fail "the build made no remote-loop-holder ($log)"
bin="$(swift build --package-path "$BUILD/src" -c release --show-bin-path 2>/dev/null)"
cp "$bin/belfry-beta" "$bin/belfry-host-beta" "$BUILD/out/" || fail "the Belfry build made no belfry-beta or belfry-host-beta ($log)"
for b in "$bin"/*.bundle(N); do cp -R "$b" "$BUILD/out/"; done
rm -rf "$OUT"
mv "$BUILD/out" "$OUT" || fail "mv to $OUT"

# Keep the three newest builds.
for old in "$WORK"/belfry-[0-9a-f](#c40)(N/om[4,-1]); do rm -rf "$old"; done
print -r -- "$OUT"
