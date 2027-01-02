#!/bin/zsh
# remote-loop-prompts.sh — builds what the remote loop's `prompts-…` scenarios
# (#1354) need in the VM besides Belfry, into a new folder for
# `run-remote-loop-vm.sh --prompt-tools`:
#
#   tools/remote-loop-prompts.sh <folder> [<commit-ish of the Windows project>]
#
# `bin/` has that project's `promptwatch`, `windows`, its test app PromptLab and its
# guest tools, and `login-type` (tools/remote-loop-login.swift). `windows.tar` has its
# sources, for its guest scripts. Its checkout (next to Batty's main checkout, or
# $WINDOWS_REPO) is only read, through `git archive`. Nothing that is built runs here:
# it would show permission prompts, and everything but `promptwatch` and `windows`
# refuses to run outside a VM.
# Exit 0, or 1 with one line on stderr that says why.

set -uo pipefail

REPO="${0:A:h:h}"
fail() { print -r -- "$*" >&2; exit 1; }
[[ -n "${1:-}" ]] || fail "usage: remote-loop-prompts.sh <folder> [<commit-ish>]"
mkdir "$1" || fail "$1 has to be a new folder"
OUT="${1:A}"
main_checkout="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)" || fail "not a git checkout: $REPO"
WINDOWS_REPO="${WINDOWS_REPO:-${main_checkout:h:h}/Windows}"
SHA="$(git -C "$WINDOWS_REPO" rev-parse --verify --quiet "${2:-HEAD}^{commit}")" || fail "no commit ${2:-HEAD} in $WINDOWS_REPO"

mkdir "$OUT/src" "$OUT/bin" || fail "mkdir in $OUT"
git -C "$WINDOWS_REPO" archive -o "$OUT/windows.tar" "$SHA" && tar -x -C "$OUT/src" -f "$OUT/windows.tar" || fail "git archive of $SHA"
print -r -- "==> Building the prompt tools of ${SHA[1,10]} (log: $OUT/build.log)"
# Its own build function, so that the programs are the ones its scenarios use.
/bin/bash -c 'source "$1/scripts/vm-lib.sh" && vm_build_tools "$1" "$2" "$3"' bash "$OUT/src" "$OUT/build" "$OUT/bin" > "$OUT/build.log" 2>&1 \
  || fail "the build failed ($OUT/build.log)"
swiftc -O -target arm64-apple-macosx26.0 "$REPO/tools/remote-loop-login.swift" -o "$OUT/bin/login-type" >> "$OUT/build.log" 2>&1 || fail "login-type ($OUT/build.log)"
for one in promptwatch windows prompt-ui vm-screen PromptLab.app/Contents/MacOS/PromptLab; do
  [[ -x "$OUT/bin/$one" ]] || fail "the build made no $one ($OUT/build.log)"
done
print -r -- "$SHA" > "$OUT/commit.txt"
print -r -- "$OUT"
