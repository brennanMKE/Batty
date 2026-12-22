#!/bin/zsh
# guest-setup.sh — prepare a disposable Tart clone for the demo scenes (#0505, #0802).
#
# Runs INSIDE the guest only, called by tools/run-ui-tests-vm.sh in demo mode.
# Never run it on a host Mac: it rewrites ~/.zshrc and ~/.zshenv, hides the
# Dock and installs Node into ~/.local.
#
# Usage (in the guest):
#   guest-setup.sh <path-to-built-Batty-Beta.app> [owner/repo ...]
#
# It creates the local repos the featured clips use (~/Developer/acme-web and
# ~/Developer/demo/notes), installs Node LTS into ~/.local/node, an empty
# ~/.claude so Settings detects an agent host, and the agent stand-in as
# ~/.local/bin/agent. It clones nothing unless repos are named. Everything is
# best effort and logged: what fails is reported on the last line and the run
# continues, so the scene that needs it fails by name, not the setup.

set -u

APP="$1"; shift
REPOS=("$@")

DEV="$HOME/Developer"
BIN="$HOME/.local/bin"
FAILED=()
mkdir -p "$DEV" "$BIN"
export PATH="$BIN:/opt/homebrew/bin:/usr/local/bin:$PATH"

log() { print -r -- "[demo-setup $(date +%H:%M:%S)] $*"; }
bounded() { local secs="$1"; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' -- "$secs" "$@"; }

git config --global user.name "Batty Demo"
git config --global user.email "demo@batty.invalid"
git config --global init.defaultBranch main
git config --global advice.detachedHead false
git config --global --add safe.directory '*'

# --- Shell: what every Pane's zsh will source ----------------------------------

cat > "$HOME/.zshenv" <<'ENV'
export PATH="$HOME/.local/bin:$PATH"
export NODE_NO_WARNINGS=1
unset OS_ACTIVITY_DT_MODE
ENV

cat > "$HOME/.zshrc" <<'RC'
export PATH="$HOME/.local/bin:$PATH"
export NODE_NO_WARNINGS=1
export GIT_PAGER=cat
export CLICOLOR=1
# XCUITest launches the app with OS_ACTIVITY_DT_MODE=YES, which makes every
# os_log line of a CLI run in a Pane print to the terminal.
unset OS_ACTIVITY_DT_MODE
# The scenes learn a command was submitted from this file (BattyUITests/DemoSceneTests).
preexec() { [[ -n "$DEMO_PREEXEC_FILE" ]] && print -r -- "$1" > "$DEMO_PREEXEC_FILE"; }
RC_BATTY_ALIAS
PROMPT='%F{141}%1~%f %F{245}>%f '
RPROMPT=''
alias ls='ls -G'
setopt NO_BEEP
RC

# --- Desktop: no Dock in the frame ---------------------------------------------

defaults write com.apple.dock autohide -bool true
defaults write com.apple.dock autohide-delay -float 1000
killall Dock >/dev/null 2>&1 || true

# --- The batty command ------------------------------------------------------------
# The ad-hoc Beta embeds the CLI as "batty"; the dangling link is fine until
# the app is built.

# An alias, not a symlink on PATH: the CLI finds its app bundle from argv[0],
# which is only a path when it is invoked by one.
rm -f "$BIN/batty"
print -r -- "alias batty='\"$APP/Contents/Resources/bin/batty\"'" > "$HOME/.demo-batty-alias"
sed -i '' "/RC_BATTY_ALIAS/{
r $HOME/.demo-batty-alias
d
}" "$HOME/.zshrc"
log "batty -> $APP/Contents/Resources/bin/batty"

# --- Repositories ---------------------------------------------------------------

clone() {
  local slug="$1" dest="$DEV/$1"
  if [[ -d "$dest/.git" ]]; then log "$slug already present"; return 0; fi
  mkdir -p "${dest:h}"
  local attempt
  for attempt in 1 2 3; do
    log "cloning $slug (attempt $attempt)"
    rm -rf "$dest"
    if bounded 1500 git clone --depth 1 --single-branch --quiet "https://github.com/$slug.git" "$dest"; then
      log "cloned $slug: $(du -sh "$dest" | cut -f1)"
      return 0
    fi
  done
  FAILED+=("clone:$slug")
  return 1
}

if (( ${#REPOS} )); then
  for slug in $REPOS; do clone "$slug" & done
  wait
  for slug in $REPOS; do [[ -d "$DEV/$slug/.git" ]] || FAILED+=("clone:$slug"); done
fi

# --- Local demo repos --------------------------------------------------------------
# Small made-up repos the scenes open. No network, no real hosts or accounts.

local_repo() {
  local name="$1" dest="$DEV/demo/$1"
  if [[ -d "$dest/.git" ]]; then log "demo/$name already present"; return 0; fi
  rm -rf "$dest"
  mkdir -p "$dest"
  case "$name" in
    notes)
      print -r -- "# Notes

Meeting notes and ideas." > "$dest/README.md"
      print -r -- "# Launch checklist

- Record the demo clips
- Update the changelog
- Tag the release" > "$dest/launch.md"
      print -r -- "# Ideas

- Saved layouts per branch
- A quieter Bell Feed" > "$dest/ideas.md"
      ;;
  esac
  if (cd "$dest" && git init -q && git add -A && git commit -qm "Initial commit" \
      && print -r -- "- Write the release notes" >> launch.md && git commit -qam "Add release notes task" \
      && print -r -- "- Share a Project with the team" >> ideas.md && git commit -qam "Add sharing idea"); then
    log "created demo/$name"
  else
    FAILED+=("local:$name")
  fi
}

local_repo notes

# --- acme-web: the sample app every featured clip uses ------------------------------
# Dependency-free, so `npm run dev` and `npm test` run with no npm install.

acme_web() {
  local dest="$DEV/acme-web"
  if [[ -d "$dest/.git" ]]; then log "acme-web already present"; return 0; fi
  rm -rf "$dest"
  mkdir -p "$dest/src" "$dest/test"
  cat > "$dest/package.json" <<'JSON'
{
  "name": "acme-web",
  "version": "0.1.0",
  "private": true,
  "type": "module",
  "scripts": {
    "dev": "node server.js",
    "test": "node --test"
  }
}
JSON
  cat > "$dest/server.js" <<'JS'
import http from "node:http";
import { writeFileSync } from "node:fs";

const port = 5173;
const todos = [{ id: 1, title: "Ship the demo", done: false }];

const server = http.createServer((req, res) => {
  let status = 200;
  let body;
  if (req.url === "/api/todos") body = JSON.stringify(todos);
  else if (req.url === "/api/health") body = JSON.stringify({ ok: true });
  else if (req.url === "/") body = "<h1>Acme Web</h1>";
  else { status = 404; body = "not found"; }
  res.writeHead(status);
  res.end(body);
  console.log(`${new Date().toLocaleTimeString()}  GET ${req.url} ${status}`);
});

server.listen(port, "127.0.0.1", () => {
  console.log(`acme-web dev server listening on http://127.0.0.1:${port}/`);
  if (process.env.DEMO_READY_FILE) writeFileSync(process.env.DEMO_READY_FILE, "ready");
});
JS
  cat > "$dest/src/app.ts" <<'TS'
export interface Todo {
  id: number;
  title: string;
  done: boolean;
}

export function addTodo(list: Todo[], title: string): Todo[] {
  const id = list.length + 1;
  return [...list, { id, title, done: false }];
}

export function toggle(list: Todo[], id: number): Todo[] {
  return list.map((t) => (t.id === id ? { ...t, done: !t.done } : t));
}

export function remaining(list: Todo[]): number {
  return list.filter((t) => !t.done).length;
}
TS
  cat > "$dest/test/app.test.js" <<'JS'
import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { addTodo, toggle, remaining } from "../src/app.ts";

const pause = () => new Promise((resolve) => setTimeout(resolve, 400));
const ping = async (path) => {
  try { await fetch(`http://127.0.0.1:5173${path}`); } catch {}
};

describe("todos", () => {
  it("adds a todo", async () => {
    await ping("/");
    await pause();
    assert.equal(addTodo([], "Write tests").length, 1);
  });
  it("toggles a todo", async () => {
    await ping("/api/todos");
    await pause();
    assert.equal(toggle(addTodo([], "a"), 1)[0].done, true);
  });
  it("counts what is left", async () => {
    await pause();
    assert.equal(remaining(addTodo(addTodo([], "a"), "b")), 2);
  });
});

describe("api", () => {
  it("answers the health check", async () => {
    await ping("/api/health");
    await pause();
    assert.ok(true);
  });
  it("lists todos", async () => {
    await ping("/api/todos");
    await pause();
    assert.ok(true);
  });
  it("keeps ids unique", async () => {
    await pause();
    const list = addTodo(addTodo([], "a"), "b");
    assert.notEqual(list[0].id, list[1].id);
  });
});
JS
  print -r -- "# acme-web

A small todo app. \`npm run dev\` serves it on :5173, \`npm test\` runs the tests." > "$dest/README.md"
  print -r -- "node_modules/" > "$dest/.gitignore"
  if (cd "$dest" && git init -q && git add -A && git commit -qm "Initial commit"); then
    cat >> "$dest/src/app.ts" <<'TS'

export function clearDone(list: Todo[]): Todo[] {
  return list.filter((t) => !t.done);
}
TS
    print -r -- "
Run \`npm test -- --watch\` while you work." >> "$dest/README.md"
    cat > "$dest/src/todo-list.ts" <<'TS'
import { Todo } from "./app.ts";

export function render(list: Todo[]): string {
  return list.map((t) => `${t.done ? "[x]" : "[ ]"} ${t.title}`).join("\n");
}
TS
    log "created acme-web"
  else
    FAILED+=("local:acme-web")
  fi
}

acme_web

# --- Node LTS (no Homebrew, no golden-image change) ---------------------------------

if ! "$BIN/node" --version >/dev/null 2>&1; then
  log "installing Node 24"
  NODE_DIR="$HOME/.local/node"
  NT="$(mktemp -d)"
  if bounded 120 curl -fsSL -o "$NT/SHASUMS256.txt" https://nodejs.org/dist/latest-v24.x/SHASUMS256.txt; then
    line="$(grep -E ' node-v24\.[0-9.]+-darwin-arm64\.tar\.gz$' "$NT/SHASUMS256.txt" | head -1)"
    sum="${line%% *}"; file="${line##* }"
    if [[ -n "$file" ]] && bounded 300 curl -fsSL -o "$NT/$file" "https://nodejs.org/dist/latest-v24.x/$file" \
       && [[ "$(shasum -a 256 "$NT/$file" | cut -d' ' -f1)" == "$sum" ]]; then
      rm -rf "$NODE_DIR"; mkdir -p "$NODE_DIR"
      tar -xzf "$NT/$file" -C "$NODE_DIR" --strip-components=1
      xattr -cr "$NODE_DIR" 2>/dev/null
      for b in node npm npx; do ln -sf "$NODE_DIR/bin/$b" "$BIN/$b"; done
      "$BIN/npm" config set update-notifier false >/dev/null 2>&1
      "$BIN/npm" config set fund false >/dev/null 2>&1
    else
      FAILED+=("tool:node")
    fi
  else
    FAILED+=("tool:node")
  fi
  rm -rf "$NT"
fi
"$BIN/node" --version >/dev/null 2>&1 && log "node: $("$BIN/node" --version)" || FAILED+=("tool:node-missing")

# --- Clip 03: agent host and the stand-in --------------------------------------------
# An empty ~/.claude makes Claude Code a detected host in Settings. No agent is installed.

mkdir -p "$HOME/.claude"
print -r -- "$APP/Contents/Resources/bin/batty" > "$HOME/.demo-batty-cli"
if cp "${0:A:h}/agent-standin.sh" "$BIN/agent" && chmod +x "$BIN/agent"; then
  log "agent stand-in -> $BIN/agent"
else
  FAILED+=("tool:agent-standin")
fi

# --- Hero screenshot (#1031): six Project folders, the agent text and the load --------

hero_repo() {
  local name="$1" title="$2" dest="$DEV/demo/$1"
  if [[ -d "$dest/.git" ]]; then log "demo/$name already present"; return 0; fi
  mkdir -p "$dest"
  print -r -- "# $title" > "$dest/README.md"
  if (cd "$dest" && git init -q && git add -A && git commit -qm "Initial commit"); then
    log "created demo/$name"
  else
    FAILED+=("local:$name")
  fi
}

hero_repo storefront "Storefront"
hero_repo payments-api "Payments API"
hero_repo mobile-app "Mobile App"
hero_repo docs-site "Docs Site"
hero_repo infrastructure "Infrastructure"
hero_repo design-tokens "Design Tokens"

if cp "${0:A:h}/hero-agent.sh" "$BIN/hero-agent" && chmod +x "$BIN/hero-agent" \
   && cp "${0:A:h}/hero-load.mjs" "$BIN/hero-load.mjs"; then
  log "hero-agent and hero-load -> $BIN"
else
  FAILED+=("tool:hero")
fi

# DEMO_HIDPI=<W>x<H>: a 2x desktop of that point size, from a virtual display that lives as
# long as this launchd agent (see guest-hidpi.m); a 1x desktop of that size if that fails.
if [[ -n "${DEMO_HIDPI:-}" ]]; then
  hidpi_log="$HOME/.demo-hidpi.log" hidpi_plist="$HOME/.demo-hidpi.plist"
  rm -f "$hidpi_log"
  if bounded 120 /usr/bin/xcrun clang -fobjc-arc -framework Foundation -framework CoreGraphics \
       "${0:A:h}/guest-hidpi.m" -o "$BIN/guest-hidpi"; then
    cat > "$hidpi_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>demo.hidpi</string>
<key>ProgramArguments</key><array><string>$BIN/guest-hidpi</string><string>serve</string><string>${DEMO_HIDPI%x*}</string><string>${DEMO_HIDPI#*x}</string></array>
<key>RunAtLoad</key><true/>
<key>StandardOutPath</key><string>$hidpi_log</string>
<key>StandardErrorPath</key><string>$hidpi_log</string>
</dict></plist>
PLIST
    bounded 20 /bin/launchctl bootstrap "gui/$(id -u)" "$hidpi_plist"
    for _ in {1..90}; do grep -q '^result:' "$hidpi_log" 2>/dev/null && break; sleep 1; done
  fi
  [[ -f "$hidpi_log" ]] && while IFS= read -r l; do log "display: $l"; done < "$hidpi_log"
  log "display: seen by a new process: $("$BIN/guest-hidpi" show 2>&1)"
  grep -q '^result: 2x' "$hidpi_log" 2>/dev/null || FAILED+=("hidpi:$DEMO_HIDPI")
fi

log "done. failures: ${FAILED[*]:-none}"
exit 0
