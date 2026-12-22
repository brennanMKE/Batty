#!/bin/zsh
# hero-agent.sh — the text in the website hero screenshot's agent Panes (#1031).
#
#   hero-agent checkout|docs
#
# Installed into the disposable Tart clone as ~/.local/bin/hero-agent by
# guest-setup.sh and started by BattyUITests/DemoSceneTests/testHeroShot. It is
# a script, not an agent: it prints a fixed exchange and waits at the prompt.
# Plain word labels, so it resembles no product's agent UI. Lines stay within
# 58 columns (checkout) and 34 columns (docs), or they wrap in the shot.

set -u

R=$'\e[0m' B=$'\e[1m'
YOU=$'\e[1;33m' AGENT=$'\e[1;36m' READ=$'\e[34m' EDIT=$'\e[35m' RUN=$'\e[33m' ADD=$'\e[32m' DEL=$'\e[31m'

line() { print -r -- "${1}${(r:7:)2}${R}${3:-}"; }
text() { print -r -- "       $1"; }

checkout() {
  line "$YOU"   you   "${B}Make shipping free for orders of \$50 or more.${R}"
  print
  line "$AGENT" agent "I'll check how the cart adds up totals first."
  line "$READ"  read  "src/cart.ts"
  line "$READ"  read  "src/shipping.ts"
  line "$EDIT"  edit  "src/shipping.ts        ${ADD}+12${R} ${DEL}-3${R}"
  line "$EDIT"  edit  "test/shipping.test.ts  ${ADD}+18${R}"
  line "$RUN"   run   "npm test"
  print
  text "${ADD}pass${R}  flat rate under \$50"
  text "${ADD}pass${R}  free at \$50 and over"
  text "${ADD}pass${R}  discount applies before shipping"
  text "24 tests passed"
  print
  line "$AGENT" agent "Done. Orders of \$50 or more now ship free, and the"
  text "cart shows how much is left to get there."
  print
}

docs() {
  line "$YOU"   you   "${B}Are the docs up to date?${R}"
  print
  line "$READ"  read  "docs/shipping.md"
  line "$READ"  read  "docs/checkout.md"
  line "$EDIT"  edit  "docs/shipping.md  ${ADD}+6${R} ${DEL}-2${R}"
  line "$RUN"   run   "npm run check-links"
  text "41 links, 0 broken"
  print
  line "$AGENT" agent "Updated the shipping page"
  text "to match the new rule."
  print
}

case "${1:-}" in
  checkout|docs) ;;
  *) print -u2 "usage: hero-agent checkout|docs"; exit 64 ;;
esac

clear
"$1"
print -n -- "${YOU}you    ${R}"
[[ -n "${DEMO_HERO_READY_DIR:-}" ]] && : > "$DEMO_HERO_READY_DIR/$1"
IFS= read -r _
