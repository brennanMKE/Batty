#!/bin/zsh
# make-hero.sh — retake the website and README screenshot (#1031).
#
#   tools/demo/make-hero.sh record [--1x]        # VM: take the frames, export them, make a contact sheet
#   tools/demo/make-hero.sh probe                # VM: guest setup only; prints the display modes
#   tools/demo/make-hero.sh export <run-id>      # pull the frames out of a run's result bundle again
#   tools/demo/make-hero.sh sheet <run-id>       # contact sheet, 870 px and 360 px previews
#   tools/demo/make-hero.sh build <icons.png> <names.png> <phone.png> [out-dir]   # the four final images
#
# The scene is BattyUITests/DemoSceneTests/testHeroShot. It runs only in the
# Tart VM, through tools/run-ui-tests-vm.sh in demo mode, which exports
# `git archive HEAD`: COMMIT FIRST, and run it from a tree with the app code
# the shot must show (a release branch, not main). Everything else edits files
# on the host. Frames land in build/demo/hero-<run-id>/ (gitignored).
#
# `build` writes batty-projects-icons.jpg, batty-projects-names.jpg,
# batty-projects-phone.jpg and batty-social-projects.jpg (from the icons frame), into website/assets/ unless told otherwise. It
# scales, crops and rounds the Window's corners; it never changes what the app
# drew. Nothing here deploys the website.

set -euo pipefail

HERE="${0:A:h}"
REPO="${HERE:h:h}"
OUT_ROOT="$REPO/build/demo"
TEST="BattyUITests/DemoSceneTests/testHeroShot"

log()  { print -r -- "==> $*"; }
fail() { print -r -- "!! $*" >&2; exit 1; }

images() { xcrun swift "$HERE/hero-images.swift" "$@"; }

export_run() {
  local bundle="$REPO/build/ui-tests/$1/UITests.xcresult" out="$OUT_ROOT/hero-$1" stage
  [[ -d "$bundle" ]] || fail "no $bundle"
  mkdir -p "$out"
  "$REPO/tools/export-ui-screenshots.sh" "$bundle" "$out" hero.
  stage="$(mktemp -d "${TMPDIR:-/tmp}/make-hero.XXXXXX")"
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$stage" --filter 'hero.info*' > /dev/null || true
  local info=( "$stage"/*.json(N) )
  info=( ${info:#*/manifest.json} )
  (( ${#info} )) && cp "${info[1]}" "$out/hero.info.json"
  rm -rf "$stage"
  log "Frames in $out"
}

sheet() {
  local dir="$OUT_ROOT/hero-$1"
  [[ -d "$dir" ]] || fail "no $dir"
  images sheet "$dir"
  log "Contact sheet: $dir/sheet.png, previews: $dir/preview/"
}

run_vm() {
  local display="$1" hidpi="$2" setup_only="$3" log_file rc bundle run
  [[ -z "$(git -C "$REPO" status --porcelain -- BattyUITests tools BattyKit Batty)" ]] || fail "uncommitted changes: the VM runner tests 'git archive HEAD'; commit first"
  log "App commit: $(git -C "$REPO" log -1 --format='%h %s'), $(git -C "$REPO" describe --tags --always)"
  log_file="$(mktemp "${TMPDIR:-/tmp}/make-hero-record.XXXXXX")"
  set +e
  BATTY_UI_DEMO=1 BATTY_UI_DEMO_DISPLAY="$display" BATTY_UI_DEMO_HIDPI="$hidpi" BATTY_UI_DEMO_SETUP_ONLY="$setup_only" \
    "$REPO/tools/run-ui-tests-vm.sh" "$TEST" 2>&1 | tee "$log_file"
  rc=${pipestatus[1]}
  set -e
  [[ -n "$setup_only" ]] && return $rc
  bundle="$(sed -n 's/^==> Result bundle: //p' "$log_file" | tail -1)"
  [[ -d "$bundle" ]] || fail "no result bundle came back (runner exit $rc)"
  run="${bundle:h:t}"
  log "Recorded run $run (runner exit $rc)"
  export_run "$run"
  sheet "$run"
  return $rc
}

cmd="${1:-}"; (( $# )) && shift
case "$cmd" in
  record)
    if [[ "${1:-}" == --1x ]]; then run_vm 1200x800px "" ""; else run_vm 2400x1600px 1200x800 ""; fi ;;
  probe)  run_vm 2400x1600px 1200x800 1 ;;
  export) [[ -n "${1:-}" ]] || fail "usage: make-hero.sh export <run-id>"; export_run "$1" ;;
  sheet)  [[ -n "${1:-}" ]] || fail "usage: make-hero.sh sheet <run-id>"; sheet "$1" ;;
  build)
    (( $# >= 3 )) || fail "usage: make-hero.sh build <icons.png> <names.png> <phone.png> [out-dir]"
    out="${4:-$REPO/website/assets}"
    mkdir -p "$out"
    images build "${1:A}" "${2:A}" "${3:A}" "$REPO/Artwork/AppIcon.png" "${out:A}"
    chmod 644 "$out"/batty-projects-{icons,names,phone}.jpg "$out"/batty-social-projects.jpg ;;
  *)      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac
