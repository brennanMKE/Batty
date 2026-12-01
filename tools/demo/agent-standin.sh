#!/bin/zsh
# agent-standin.sh — the coding agent's side of featured demo clip 03 (#0802).
#
# Installed into the disposable Tart clone as ~/.local/bin/agent by
# guest-setup.sh and started by BattyUITests/DemoSceneTests off camera. It is
# not an agent: it answers two scripted requests by running the same batty CLI
# calls an agent makes through Batty's MCP tools, and prints each command
# before running it. Plain text only, so it resembles no product's agent UI.
#
# Environment: BATTY_PANE_ID (set in every Batty terminal Pane),
# DEMO_PREEXEC_FILE (each line read is written there, the scenes' "submitted"
# signal), DEMO_AGENT_CONTINUE_FILE (when set, the cleanup step waits for it).

set -u

CLI_FILE="$HOME/.demo-batty-cli"
[[ -r "$CLI_FILE" ]] || { print -r -- "agent: no batty CLI path in $CLI_FILE"; exit 1; }
BATTY_CLI="$(<"$CLI_FILE")"
TEST_PANE=""

say() { print -r -- "agent: $*"; }
show() { print -r -- "\$ batty $*"; }

json_field() {
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const i=s.indexOf("{");try{const v=JSON.parse(s.slice(i))[process.argv[1]];console.log(v===undefined?"":v)}catch{console.log("")}})' "$1"
}

run_tests() {
  say "Running the tests in a split. I'll tell you when they finish."
  show 'pane split --command "npm test" --wait --notify --json'
  local out
  out="$("$BATTY_CLI" pane split --command "npm test" --wait --notify --json 2>/dev/null)"
  TEST_PANE="$(print -r -- "$out" | json_field paneID)"
  local code="$(print -r -- "$out" | json_field exitCode)"
  if [[ "$code" == 0 ]]; then
    say "Tests passed (exit 0)."
  else
    say "Tests failed (exit ${code:-unknown})."
  fi
}

start_server() {
  say "Starting the dev server."
  show 'server start --port 5173 --name acme-web --wait -- npm run dev'
  "$BATTY_CLI" server start --port 5173 --name acme-web --wait -- npm run dev >/dev/null 2>&1
  say "Dev server is listening on :5173."
  if [[ -n "${DEMO_AGENT_CONTINUE_FILE:-}" ]]; then
    while [[ ! -e "$DEMO_AGENT_CONTINUE_FILE" ]]; do sleep 0.2; done
  fi
  if [[ -n "$TEST_PANE" ]]; then
    say "Closing the test Pane I opened."
    show "pane close --pane $TEST_PANE"
    "$BATTY_CLI" pane close --pane "$TEST_PANE" >/dev/null 2>&1
  fi
}

clear
print -r -- "agent ready"
while true; do
  print -n -- "> "
  IFS= read -r line || break
  [[ -n "${DEMO_PREEXEC_FILE:-}" ]] && print -r -- "$line" > "$DEMO_PREEXEC_FILE"
  case "${line:l}" in
    *"dev server"*) start_server ;;
    *test*)         run_tests ;;
    "")             ;;
    *)              say "I can only do the demo steps." ;;
  esac
done
