#!/bin/bash

# Bash reads scripts incrementally. Run from a private snapshot so an editor or
# repository update cannot change the file underneath an in-progress setup.
# Only when executed: `return` succeeds solely in a sourced file, and an exec
# there would replace the caller's shell. Comparing BASH_SOURCE to $0 is not
# enough, because `bash -c 'source "$0"' setup.sh` makes them equal.
if [ "${AI_DOTFILES_SETUP_SNAPSHOT:-}" != "1" ] && ! (return 0 2>/dev/null); then
  setup_source="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  setup_snapshot=$(mktemp "${TMPDIR:-/tmp}/ai-dotfiles-setup.XXXXXX")
  cp "$setup_source" "$setup_snapshot"
  AI_DOTFILES_SETUP_SNAPSHOT=1 \
    AI_DOTFILES_SETUP_SOURCE="$setup_source" \
    AI_DOTFILES_SETUP_SNAPSHOT_PATH="$setup_snapshot" \
    exec /bin/bash "$setup_snapshot" "$@"
fi

# The running shell already has the snapshot open, so unlink it immediately.
# Commands that need the repository continue to use AI_DOTFILES_SETUP_SOURCE.
if [ -n "${AI_DOTFILES_SETUP_SNAPSHOT_PATH:-}" ]; then
  rm -f "$AI_DOTFILES_SETUP_SNAPSHOT_PATH"
fi

set -euo pipefail

# ── Colors & formatting ──────────────────────────────────────────
BOLD='\033[1m'
DIM='\033[2m'
GREEN='\033[32m'
YELLOW='\033[33m'
RED='\033[31m'
CYAN='\033[36m'
RESET='\033[0m'

ok() { echo -e "  ${GREEN}✓${RESET} $1"; }
skip() { echo -e "  ${DIM}○ $1${RESET}"; }
warn() { echo -e "  ${YELLOW}!${RESET} $1"; }
fail() { echo -e "  ${RED}✗${RESET} $1"; }
header() { echo -e "\n${BOLD}$1${RESET}"; }

# A git transfer that stalls mid-connection otherwise hangs forever: the
# unlazy re-vendor sat on one `git clone` until it was killed by hand. git
# aborts a transfer that stays under 1 KB/s for 30 seconds; every clone, fetch
# and pull started from here (vendor scripts included) inherits it.
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1000}"
export GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-30}"

DOTFILES_DIR="$(cd "$(dirname "${AI_DOTFILES_SETUP_SOURCE:-$0}")" && pwd)"
CLAUDE_DIR="$HOME/.claude"
CLAUDE_JSON="$HOME/.claude.json"
SERENA_CONFIG="$HOME/.serena/serena_config.yml"

# ── OS-aware helpers ─────────────────────────────────────────────
if [[ "$(uname -s)" == "Darwin" ]]; then
    sed_inplace() { sed -i '' "$@"; }
else
    sed_inplace() { sed -i "$@"; }
fi

# ── Asset registry ───────────────────────────────────────────────
# shellcheck source=lib/integrations.sh
source "$DOTFILES_DIR/lib/integrations.sh"
# shellcheck source=lib/links.sh
source "$DOTFILES_DIR/lib/links.sh"
# shellcheck source=lib/herdr-renderers.sh
source "$DOTFILES_DIR/lib/herdr-renderers.sh"
# install_settings calls link_file directly, before relink_all ever runs —
# every link_file call increments a counter, so it must not be left unbound
# under `set -u`.
links_reset_counters

# Postgres MCP package for self-hosted ("internal") Supabase. The old reference
# server @modelcontextprotocol/server-postgres is deprecated; this one is
# maintained and npx-native. Swap here if you ever need a different server.
SUPABASE_PG_MCP_PKG="@henkey/postgres-mcp-server"

# ── MCP server JSON generators ───────────────────────────────────
mcp_json_for() {
  local name="$1" key_val="${2:-}" extra_val="${3:-}"
  case "$name" in
    context7)
      echo '{"type":"stdio","command":"npx","args":["-y","@upstash/context7-mcp"],"env":{}}';;
    serena)
      echo '{"type":"stdio","command":"uvx","args":["--from","git+https://github.com/oraios/serena","serena","start-mcp-server","--context","ide-assistant","--enable-web-dashboard","false","--enable-gui-log-window","false"],"env":{}}';;
    morphllm-fast-apply)
      echo "{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"@morphllm/morphmcp\"],\"env\":{\"MORPH_API_KEY\":\"${key_val}\"}}";;
    headroom)
      # Bare `headroom`, not an absolute path: the binary lands in ~/.local/bin
      # on Linux and under brew or uv on macOS, and Claude Code resolves the
      # command against the PATH it was launched with.
      echo '{"type":"stdio","command":"headroom","args":["mcp","serve"],"env":{}}';;
    chrome-devtools)
      echo '{"type":"stdio","command":"npx","args":["-y","chrome-devtools-mcp@latest"],"env":{}}';;
    firecrawl)
      echo "{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"firecrawl-mcp\"],\"env\":{\"FIRECRAWL_API_KEY\":\"${key_val}\"}}";;
    github)
      echo "{\"command\":\"npx\",\"args\":[\"-y\",\"@modelcontextprotocol/server-github\"],\"env\":{\"GITHUB_PERSONAL_ACCESS_TOKEN\":\"${key_val}\"}}";;
    openrouter)
      echo "{\"command\":\"npx\",\"args\":[\"-y\",\"@mcpservers/openrouterai\"],\"env\":{\"OPENROUTER_API_KEY\":\"${key_val}\"}}";;
    apify)
      echo "{\"command\":\"npx\",\"args\":[\"-y\",\"@apify/actors-mcp-server\"],\"env\":{\"APIFY_TOKEN\":\"${key_val}\"}}";;
    digitalocean)
      echo "{\"command\":\"npx\",\"args\":[\"@digitalocean/mcp\",\"--services\",\"apps,databases\"],\"env\":{\"DIGITALOCEAN_API_TOKEN\":\"${key_val}\"}}";;
    n8n)
      local url="${extra_val:-https://REPLACE-ME.invalid/mcp-server/http}"
      echo "{\"type\":\"http\",\"url\":\"${url}\",\"headers\":{\"Authorization\":\"Bearer ${key_val}\"}}";;
    crawl4ai)
      local url="${extra_val:-https://REPLACE-ME.invalid/mcp/sse}"
      echo "{\"type\":\"sse\",\"url\":\"${url}\",\"headers\":{\"Authorization\":\"Bearer ${key_val}\"}}";;
    ui-skills)
      # The URL is fixed here rather than read from extra_val, unlike the two
      # rows above. cmd_add only prompts for extra_vars inside its needs_key
      # branch, so a keyless row has no way to collect one.
      echo '{"type":"http","url":"https://www.ui-skills.com/mcp"}';;
    playwright)
      echo '{"command":"npx","args":["@playwright/mcp@latest"]}';;
    browser-tools)
      echo '{"command":"npx","args":["-y","@agentdeskai/browser-tools-mcp@latest"]}';;
    magic)
      echo "{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"@21st-dev/magic\"],\"env\":{\"API_KEY_21ST\":\"${key_val}\"}}";;
    supabase)
      # Internal/self-hosted only — direct Postgres MCP; key_val = connection string.
      # (Cloud Supabase uses the plugin's hosted MCP instead — see configure_supabase.)
      echo "{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"${SUPABASE_PG_MCP_PKG}\"],\"env\":{\"POSTGRES_CONNECTION_STRING\":\"${key_val}\"}}";;
    *) echo '{}' ;;
  esac
}

# ── Helpers ───────────────────────────────────────────────────────
check_prereq() {
  local missing=()
  for cmd in jq git curl; do
    if ! command -v "$cmd" &>/dev/null; then
      missing+=("$cmd")
    fi
  done
  if [ ${#missing[@]} -gt 0 ]; then
    fail "Missing required tools: ${missing[*]}"
    echo "  Install them first, then re-run setup."
    exit 1
  fi
  ok "Prerequisites: jq, git, curl"
}

detect_os() {
  case "$(uname -s)" in
    Darwin) echo "macOS" ;;
    Linux)  echo "Linux" ;;
    *)      echo "Unknown" ;;
  esac
}

# ── Dependency installation (OS-aware) ───────────────────────────
# setup.sh assumes a handful of tools exist (jq/git/curl for the script itself;
# node/npm for Claude Code + npx MCP servers; gh/bun/uv per the tool-priority
# guide). Rather than fail when they're missing, install them for the two
# supported platforms: Ubuntu/Debian (apt) and macOS (Homebrew). Everything
# else is best-effort — a failed install warns and continues so the rest of
# setup still runs.
PKG_MANAGER=""          # apt | brew | unknown
SUDO=""                 # "sudo" when needed & available, else empty
APT_UPDATED="no"        # run `apt-get update` at most once

detect_pkg_manager() {
  # Darwin does not imply Homebrew. A stock Mac has none, and claiming brew
  # here made ensure_node report "Package manager: brew" and then die on
  # `brew: command not found` one line later.
  if [[ "$(uname -s)" == "Darwin" ]] && command -v brew &>/dev/null; then
    PKG_MANAGER="brew"
  elif command -v apt-get &>/dev/null; then
    PKG_MANAGER="apt"
  else
    PKG_MANAGER="unknown"
  fi
  if [ "$(id -u)" -ne 0 ] && command -v sudo &>/dev/null; then
    SUDO="sudo"
  fi
}

apt_update_once() {
  if [ "$PKG_MANAGER" = "apt" ] && [ "$APT_UPDATED" = "no" ]; then
    $SUDO apt-get update -y >/dev/null 2>&1 || true
    APT_UPDATED="yes"
  fi
}

# Install one or more packages via the detected package manager.
pkg_install() {
  case "$PKG_MANAGER" in
    brew) brew install "$@" ;;
    apt)  apt_update_once; $SUDO apt-get install -y "$@" ;;
    *)    return 1 ;;
  esac
}

# No-sudo gh fallback: drop the release binary into ~/.local/bin.
gh_install_binary() {
  local arch os tag ver
  case "$(uname -m)" in
    x86_64)        arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    *)             arch="amd64" ;;
  esac
  # cli/cli publishes Linux as .tar.gz but macOS only as .zip. This built a
  # macOS .tar.gz URL that 404s; it stayed hidden because ensure_gh only reaches
  # this fallback from the apt branch, so it has never run on a Mac.
  local ext tmp
  os="linux"; ext="tar.gz"
  [ "$(uname -s)" = "Darwin" ] && { os="macOS"; ext="zip"; }
  tag=$(curl -fsSL https://api.github.com/repos/cli/cli/releases/latest | jq -r '.tag_name')
  [ -n "$tag" ] && [ "$tag" != "null" ] || return 1
  ver="${tag#v}"
  mkdir -p "$HOME/.local/bin"
  # mktemp, not a fixed /tmp name: a predictable path is clobberable by any
  # other user on a shared box.
  tmp="$(mktemp -d)" || return 1
  curl -fsSL "https://github.com/cli/cli/releases/download/${tag}/gh_${ver}_${os}_${arch}.${ext}" \
    -o "$tmp/gh.${ext}" || { rm -rf "$tmp"; return 1; }
  case "$ext" in
    tar.gz) tar xzf "$tmp/gh.${ext}" -C "$tmp" ;;
    zip)    unzip -q "$tmp/gh.${ext}" -d "$tmp" ;;
  esac || { rm -rf "$tmp"; return 1; }
  install -m 0755 "$tmp/gh_${ver}_${os}_${arch}/bin/gh" "$HOME/.local/bin/gh" \
    || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

ensure_node() {
  if command -v node &>/dev/null && command -v npm &>/dev/null; then
    ok "node $(node -v) present"; return 0
  fi
  warn "node/npm missing — installing..."
  case "$PKG_MANAGER" in
    brew) brew install node ;;
    apt)  # apt's nodejs is often stale; use NodeSource LTS.
      curl -fsSL https://deb.nodesource.com/setup_lts.x | $SUDO -E bash - >/dev/null 2>&1 \
        && $SUDO apt-get install -y nodejs ;;
  esac

  # Fall back to nvm when no system package manager can supply node: a Mac
  # without Homebrew matches neither branch above. nvm needs no sudo, and the
  # fleet's provisioning playbook already installs node this way.
  if ! command -v node &>/dev/null; then
    [ -s "$HOME/.nvm/nvm.sh" ] || curl -fsSL \
      https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash >/dev/null 2>&1
    # shellcheck disable=SC1091
    if [ -s "$HOME/.nvm/nvm.sh" ]; then
      . "$HOME/.nvm/nvm.sh"
      nvm install --lts >/dev/null 2>&1
    fi
  fi

  command -v node &>/dev/null && ok "node $(node -v) installed" \
    || fail "node install failed — install manually, then re-run"
}

ensure_gh() {
  command -v gh &>/dev/null && { ok "gh present"; return 0; }
  warn "gh (GitHub CLI) missing — installing..."
  case "$PKG_MANAGER" in
    brew) brew install gh ;;
    apt)
      if [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; then
        $SUDO mkdir -p -m 755 /etc/apt/keyrings
        curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
          | $SUDO tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null
        $SUDO chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
          | $SUDO tee /etc/apt/sources.list.d/github-cli.list >/dev/null
        $SUDO apt-get update -y >/dev/null 2>&1 && $SUDO apt-get install -y gh
      else
        gh_install_binary   # no root: fall back to ~/.local/bin binary
      fi ;;
  esac
  command -v gh &>/dev/null || [ -x "$HOME/.local/bin/gh" ] \
    && ok "gh installed" || fail "gh install failed — install manually"
}

ensure_bun() {
  command -v bun &>/dev/null && { ok "bun present"; return 0; }
  warn "bun missing — installing (official installer → ~/.bun)..."
  curl -fsSL https://bun.sh/install | bash >/dev/null 2>&1 \
    && ok "bun installed (open a new shell to pick it up)" \
    || fail "bun install failed — see https://bun.sh"
}

ensure_uv() {
  command -v uv &>/dev/null && { ok "uv present"; return 0; }
  warn "uv missing — installing (official installer → ~/.local/bin)..."
  curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 \
    && ok "uv installed (open a new shell to pick it up)" \
    || fail "uv install failed — see https://astral.sh/uv"
}

# zsh is a nicety, not a prerequisite: the script's own hard requirements are
# git/curl/jq (see check_prereq). So this warns and returns 0 on every failure
# path — a host that cannot get a zsh must still receive its skills, settings
# and CLI updates. install_zsh_modules re-checks and skips the modules.
ensure_zsh() {
  command -v zsh &>/dev/null && { ok "zsh present"; return 0; }
  # "" and "unknown" both mean "nothing here can install a package". Testing
  # only for "unknown" missed the empty case that cmd_update used to produce.
  if [ -z "$PKG_MANAGER" ] || [ "$PKG_MANAGER" = "unknown" ]; then
    warn "zsh missing and no package manager — install it manually"
    return 0
  fi
  warn "zsh missing — installing..."
  # The `||` must sit on THIS line. As a bare command it is a set -e abort, and
  # the recovery below never runs — which is precisely how the fleet died.
  pkg_install zsh >/dev/null 2>&1 || warn "zsh install command failed"
  command -v zsh &>/dev/null && ok "zsh installed" \
    || warn "zsh install failed — install manually, then re-run"
  return 0
}

# Shared clone-or-pull for git-checkout dependencies (zinit, oh-my-zsh,
# powerlevel10k, and the omz custom plugins below): `git pull --ff-only` on
# an existing checkout is the upgrade path, and a fresh clone is the install
# path. A failed pull (local edits, diverged history) warns and leaves the
# checkout as-is instead of discarding anything.
# Usage: git_clone_or_pull <dir> <url> <label> [extra `git clone` args...]
git_clone_or_pull() {
  local dir="$1" url="$2" label="$3"
  shift 3
  if [ -d "$dir/.git" ]; then
    ok "$label present"
    git -C "$dir" pull --ff-only >/dev/null 2>&1 \
      || warn "$label: git pull --ff-only failed — left as-is (local changes?)"
    return 0
  fi
  warn "$label missing — installing..."
  mkdir -p "$(dirname "$dir")"
  git clone "$@" "$url" "$dir" >/dev/null 2>&1 \
    && ok "$label installed" \
    || fail "$label install failed — git clone $url $dir"
}

ensure_zinit() {
  local dir="$HOME/.local/share/zinit/zinit.git"
  # chmod g-rwX on the parent dir is zinit's own hardening step (it refuses
  # to load from a group-writable path); harmless to re-apply every run, not
  # just on a fresh install.
  mkdir -p "$(dirname "$dir")" && chmod g-rwX "$(dirname "$dir")"
  git_clone_or_pull "$dir" "https://github.com/zdharma-continuum/zinit" "zinit"
}

ensure_omz() {
  local dir="$HOME/.oh-my-zsh"
  git_clone_or_pull "$dir" "https://github.com/ohmyzsh/ohmyzsh.git" "oh-my-zsh" --depth=1
}

ensure_p10k() {
  local dir="$HOME/.oh-my-zsh/custom/themes/powerlevel10k"
  git_clone_or_pull "$dir" "https://github.com/romkatv/powerlevel10k.git" "powerlevel10k" --depth=1
}

# The three third-party oh-my-zsh plugins zsh/modules/plugins.zsh's `plugins=()`
# list depends on (zsh-autosuggestions, zsh-syntax-highlighting,
# zsh-completions — see the comment there for which of the six are bundled
# with omz core vs. third-party). Table-driven so a new plugin is one line,
# not a copy-pasted function. Must run after ensure_omz — it writes into
# oh-my-zsh's custom/ dir — which modules.conf's row order (40, after omz's
# 20 and p10k's 30) guarantees via install_zsh_modules.
ensure_omz_plugins() {
  local custom="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
  if [ ! -d "$HOME/.oh-my-zsh" ]; then
    warn "oh-my-zsh not present — skipping custom plugin install"
    return 0
  fi
  local name url
  while IFS='|' read -r name url; do
    [ -n "$name" ] || continue
    git_clone_or_pull "$custom/plugins/$name" "$url" "$name" --depth=1
  done <<'PLUGINS'
zsh-autosuggestions|https://github.com/zsh-users/zsh-autosuggestions
zsh-syntax-highlighting|https://github.com/zsh-users/zsh-syntax-highlighting
zsh-completions|https://github.com/zsh-users/zsh-completions
PLUGINS
}

ensure_claude() {
  command -v claude &>/dev/null && { ok "Claude Code installed"; return 0; }
  warn "Claude Code missing — installing via npm..."
  if command -v npm &>/dev/null; then
    npm install -g @anthropic-ai/claude-code >/dev/null 2>&1 \
      || $SUDO npm install -g @anthropic-ai/claude-code >/dev/null 2>&1
    command -v claude &>/dev/null && ok "Claude Code installed" \
      || fail "Claude Code install failed — run: npm install -g @anthropic-ai/claude-code"
  else
    fail "npm unavailable — cannot install Claude Code"
  fi
}

# agy (Google Antigravity) — a sibling agent CLI, installed here so a fresh
# `./setup.sh` lands it rather than waiting for the first update run. Upgrades
# are NOT handled here: scripts/agents-update.sh owns those for every agent CLI
# (`agy update`), and ansible-ai/provision-ai.yml installs it on the fleet.
#
# Not a package — a flat native binary. The bootstrapper picks the platform
# manifest, verifies the payload's published sha512, writes ~/.local/bin/agy,
# then runs `agy install` to put ~/.local/bin on PATH in the shell profile.
#
# Resolved with an explicit ~/.local/bin fallback, not just `command -v`:
# provision-ai.yml runs setup.sh through ansible, whose non-login shell leaves
# ~/.local/bin off PATH — the same reason ensure_skillspector does this.
# Fail-soft: a missing agy never blocks setup.
ensure_agy() {
  if command -v agy &>/dev/null || [ -x "$HOME/.local/bin/agy" ]; then
    ok "agy present"
    return 0
  fi
  warn "agy missing — installing (Antigravity bootstrapper → ~/.local/bin)..."
  mkdir -p "$HOME/.local/bin"
  curl -fsSL https://antigravity.google/cli/install.sh | bash >/dev/null 2>&1 \
    && ok "agy installed (~/.local/bin)" \
    || warn "agy install failed — see https://antigravity.google (non-fatal)"
}

# Shared npm-global installer for the agent-workflow CLIs below. Deliberately
# NOT used by ensure_claude above: that one is on the critical path for every
# fresh machine and stays untouched. Fail-soft — a missing npm or a failed
# install warns and continues; only git/curl/jq may abort setup.
npm_install_global() {   # <pkg> <binary> <label>
  local pkg="$1" bin="$2" label="$3"
  command -v "$bin" &>/dev/null && { ok "$label present"; return 0; }
  command -v npm &>/dev/null || { warn "$label skipped — npm unavailable"; return 0; }
  warn "$label missing — installing via npm..."
  npm install -g "$pkg@latest" >/dev/null 2>&1 \
    || $SUDO npm install -g "$pkg@latest" >/dev/null 2>&1
  command -v "$bin" &>/dev/null && ok "$label installed" \
    || warn "$label install failed — npm install -g $pkg (non-fatal)"
}

# OpenSpec + Beads — spec-driven change proposals and agent issue tracking.
# Cross-platform, unlike ensure_herdr below: useful on any host, so they follow
# the herdr-renderers precedent and run wherever setup.sh runs. npm is the only
# path that covers the Linux fleet — beads ships no apt package, and brew there
# is not a given. Both CLIs are inert until a project runs `openspec init` /
# `bd init`, so installing unconditionally costs one npm package each.
# Rationale: references/openspec-beads-plan.md
ensure_openspec() {
  # OpenSpec needs node >= 20.19. ensure_node accepts whatever node is already
  # present, so without this guard an older host fails deep inside npm's
  # EBADENGINE instead of saying why.
  local ver major minor
  ver="$(node -v 2>/dev/null)" && ver="${ver#v}" || ver=""
  if [ -z "$ver" ]; then
    warn "OpenSpec skipped — node unavailable"; return 0
  fi
  major="${ver%%.*}"; minor="${ver#*.}"; minor="${minor%%.*}"
  if [ "$major" -lt 20 ] || { [ "$major" -eq 20 ] && [ "$minor" -lt 19 ]; }; then
    warn "OpenSpec skipped — needs node >= 20.19 (have v${ver})"; return 0
  fi
  npm_install_global "@fission-ai/openspec" openspec "OpenSpec"
}

ensure_beads() {
  npm_install_global "@beads/bd" bd "Beads (bd)"
}

# herdr — agent-aware terminal session manager: the persistent session on the
# always-on node that a laptop attaches to. macOS/brew ONLY by design: the
# session lives on the Mac control nodes (macstudio/this laptop), not the Linux
# aorus fleet — so this is deliberately absent from the ansible CLI roster and
# provisioner. On Linux it no-ops (see herdr.dev/docs/install for the
# curl installer if a Linux host ever needs it).
ensure_herdr() {
  [ "$PKG_MANAGER" = "brew" ] || { skip "herdr skipped (macOS/brew only — node session backend)"; return 0; }
  command -v herdr &>/dev/null && { ok "herdr present"; return 0; }
  warn "herdr missing — installing via brew (node session backend)..."
  brew install herdr >/dev/null 2>&1 \
    && ok "herdr installed" \
    || warn "herdr install failed — brew install herdr (non-fatal)"
}

# herdr agent integrations — the hook each harness runs so herdr can show
# idle/working/blocked state and restore sessions natively. One script owns
# the target roster (pi, claude, codex, cursor, antigravity-cli, grok) and the
# per-target reporting: scripts/herdr-integrations.sh. update.sh and
# ansible-ai/provision-herdr.yml call the same one.
#
# Must run AFTER install_settings + relink_all, not in ensure_dependencies: the
# claude hook registers itself in ~/.claude/settings.json, which install_settings
# replaces (symlink, or stripped copy for Remote Control), so an earlier run
# would be undone in the same pass. No-ops without herdr; a harness that is not
# on this host is a skip inside the script, never a failure.
ensure_herdr_integrations() {
  command -v herdr &>/dev/null || { skip "herdr integrations skipped (herdr not installed)"; return 0; }
  bash "$DOTFILES_DIR/scripts/herdr-integrations.sh" \
    || warn "Some herdr integrations failed — re-run scripts/herdr-integrations.sh (non-fatal)"
}

# orca — Stably AI's Orca, an Electron IDE that orchestrates coding agents
# across terminals and git worktrees, with a bundled `orca` CLI (`orca serve`
# runs a headless runtime, `orca account add` manages Claude/Codex accounts).
# macOS only: it ships as a Homebrew cask and nothing exists for Linux, so
# like ensure_herdr this no-ops off brew.
#
# The install itself lives in scripts/install-orca.sh, shared with the update
# roster and the fleet playbook, because a plain `brew install --cask` is the
# wrong converge for this cask in three separate ways (Homebrew 7 tap trust,
# an existing DMG install, and --adopt recording the wrong version for an
# auto-updating app). The script's header carries the decision table.
ensure_orca() {
  local out
  [ "$PKG_MANAGER" = "brew" ] || { skip "orca skipped (macOS/brew only — cask)"; return 0; }
  if out="$(bash "$DOTFILES_DIR/scripts/install-orca.sh" 2>&1)"; then
    ok "$out"
  else
    warn "${out:-orca install failed} (non-fatal; see scripts/install-orca.sh)"
  fi
}

# Charm's apt repo — glow is absent from Ubuntu's archives, so it needs the
# vendor repo. Mirrors the keyring + sources.list dance ensure_gh does for the
# GitHub CLI, and like that one it needs root or sudo.
add_charm_apt_repo() {
  [ -f /etc/apt/keyrings/charm.gpg ] && return 0
  [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ] || return 1
  $SUDO mkdir -p -m 755 /etc/apt/keyrings || return 1
  curl -fsSL https://repo.charm.sh/apt/gpg.key \
    | $SUDO gpg --dearmor -o /etc/apt/keyrings/charm.gpg || return 1
  echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" \
    | $SUDO tee /etc/apt/sources.list.d/charm.list >/dev/null || return 1
  $SUDO apt-get update -y >/dev/null 2>&1 || true
}

# Content renderers for the herdr-file-viewer plugin. The viewer pipes file
# content to bat / delta / glow on stdin and silently degrades that pane to
# plain text when one is absent — so the plugin "works" while losing syntax
# highlighting, colorized diffs and rendered markdown.
#
# Cross-platform, and the per-OS naming is the whole trap:
#   package      brew binary   apt binary
#   bat          bat           batcat   <- Debian renamed it (bacula-console clash)
#   git-delta    delta         delta
#   glow         glow          glow     <- not in Ubuntu; needs Charm's apt repo
# The viewer's default syntax command invokes `bat`, so on apt we expose a shim
# in ~/.local/bin rather than rewrite the plugin's own config.
ensure_herdr_renderers() {
  local pair missing_pkgs=""
  case "$PKG_MANAGER" in
    brew)
      for pair in bat:bat git-delta:delta glow:glow; do
        command -v "${pair#*:}" &>/dev/null || missing_pkgs="$missing_pkgs ${pair%%:*}"
      done
      if [ -n "$missing_pkgs" ]; then
        warn "herdr renderers missing —${missing_pkgs} (viewer panes fall back to plain text)"
        # shellcheck disable=SC2086
        brew install $missing_pkgs >/dev/null 2>&1 \
          && ok "herdr renderers installed —${missing_pkgs}" \
          || warn "renderer install failed — brew install${missing_pkgs} (non-fatal)"
      else
        ok "herdr renderers present (bat, delta, glow)"
      fi
      ;;
    apt)
      # glow is not in Ubuntu; with Charm's repo added it becomes an ordinary
      # apt candidate and the shared installer picks it up.
      if ! command -v glow &>/dev/null; then
        add_charm_apt_repo || warn "glow skipped — Charm apt repo needs root (non-fatal)"
      fi
      herdr_apt_install_renderers
      ;;
    *)
      skip "herdr renderers skipped (no supported package manager)"
      ;;
  esac
}

# cass — searches this machine's local coding-agent session history (Codex,
# Claude Code, Cursor, Aider and ~20 more) from one index. Every host gets it:
# the archive is per-machine, so a worker's history is only searchable on that
# worker.
#
# Two install paths because the fleet has no Homebrew: brew has a tap with
# bottles for macOS, and the Linux boxes take the upstream installer, which
# fetches a prebuilt cass-linux-amd64 release asset (--verify checks the
# published sha256, so no source build and no Rust toolchain).
#
# The agent-facing SKILL.md is fetched at install time rather than vendored
# into skills/. cass is MIT with a rider forbidding making the software or
# derivative works available to OpenAI/Anthropic, and this repo is public —
# so the file lands on the host and never in git. See references/cass.md.
ensure_cass() {
  # Judge cass by whether it RUNS, not by whether it is on PATH. The prebuilt
  # linux-amd64 asset is built against glibc 2.39 (Ubuntu 24.04); on 22.04 it
  # installs cleanly and then dies with "GLIBC_2.39 not found" on every call.
  # `command -v` is true for that corpse, so a presence check would report
  # success forever and update.sh would keep upgrading a binary that cannot
  # start. Remove it instead and say why.
  if cass --version &>/dev/null; then
    ok "cass present ($(cass --version 2>/dev/null | head -1))"
  elif command -v cass &>/dev/null; then
    warn "cass is installed but will not run here — removing"
    cass --version 2>&1 | head -1 | sed 's/^/    /'
    rm -f "$HOME/.local/bin/cass"
    warn "cass unavailable on this host (prebuilt binary needs glibc >= 2.39)"
    warn "  build once on a same-release host and copy the binary over —"
    warn "  see 'Ubuntu 22.04' in references/cass.md"
    return 0
  elif [ "$PKG_MANAGER" = "brew" ]; then
    warn "cass missing — installing via brew tap..."
    brew tap dicklesworthstone/tap >/dev/null 2>&1 || true
    brew install dicklesworthstone/tap/cass >/dev/null 2>&1 \
      && ok "cass installed" \
      || warn "cass install failed — brew install dicklesworthstone/tap/cass (non-fatal)"
  else
    warn "cass missing — installing (upstream installer → ~/.local/bin)..."
    mkdir -p "$HOME/.local/bin"
    curl -fsSL "https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/install.sh" \
      | bash -s -- --easy-mode --verify >/dev/null 2>&1 \
      && ok "cass installed (~/.local/bin)" \
      || warn "cass install failed — see github.com/Dicklesworthstone/coding_agent_session_search (non-fatal)"
  fi

  # Same test after installing: a fresh install can still be unrunnable.
  if ! cass --version &>/dev/null; then
    if command -v cass &>/dev/null; then
      warn "cass installed but will not run — removing (glibc too old?)"
      rm -f "$HOME/.local/bin/cass"
    fi
    return 0
  fi
  fetch_cass_skill
}

# Pull the agent-facing skill straight from upstream onto this host. Deliberately
# NOT committed to skills/ — see the licence note on ensure_cass above.
fetch_cass_skill() {
  local dest="$CLAUDE_DIR/skills/cass"
  mkdir -p "$dest"
  if curl -fsSL --max-time 20 \
    "https://raw.githubusercontent.com/Dicklesworthstone/coding_agent_session_search/main/SKILL.md" \
    -o "$dest/SKILL.md.tmp" 2>/dev/null && [ -s "$dest/SKILL.md.tmp" ]; then
    mv "$dest/SKILL.md.tmp" "$dest/SKILL.md"
    ok "cass skill fetched → ~/.claude/skills/cass/"
  else
    rm -f "$dest/SKILL.md.tmp"
    [ -f "$dest/SKILL.md" ] \
      && warn "cass skill fetch failed — keeping the existing copy" \
      || warn "cass skill fetch failed — agents lose the usage guide (non-fatal)"
  fi
}

# skillspector — NVIDIA's security scanner for agent skills. Scans a skill
# bundle for prompt injection, data exfiltration, over-broad permissions and
# supply-chain risk BEFORE it gets installed. Every host gets it: skills arrive
# per-machine (a plugin install, a clone into ~/.claude/skills), so the gate has
# to sit where the install happens.
#
# Python, so it rides on `uv tool` — ensure_uv runs earlier in
# ensure_dependencies, and the guard below keeps this a no-op if that failed.
# CLI only: the `[mcp]` extra pulls in FastMCP to serve `skillspector mcp`, and
# nothing in this stack calls it. Add it here if that changes.
#
# The agent-facing SKILL.md is fetched at install time rather than vendored into
# skills/, same as cass — but for a different reason. SkillSpector is Apache-2.0,
# so committing it would be perfectly legal; it would just rot. Upstream revises
# the skill in lockstep with the scanner, and a stale vendored copy would tell
# agents to run checks the installed binary no longer has.
# Both binaries are resolved with an explicit ~/.local/bin fallback, not just
# `command -v`: provision-ai.yml runs this through ansible, whose non-login shell
# leaves ~/.local/bin off PATH — the same reason agents-update.sh has resolve_tool.
ensure_skillspector() {
  local uv_bin
  uv_bin="$(command -v uv 2>/dev/null || true)"
  [ -n "$uv_bin" ] || { [ -x "$HOME/.local/bin/uv" ] && uv_bin="$HOME/.local/bin/uv"; }

  if command -v skillspector &>/dev/null || [ -x "$HOME/.local/bin/skillspector" ]; then
    ok "skillspector present"
  elif [ -z "$uv_bin" ]; then
    warn "skillspector skipped — uv unavailable (non-fatal)"
    return 0
  else
    warn "skillspector missing — installing via uv tool..."
    if "$uv_bin" tool install "git+https://github.com/NVIDIA/skillspector.git" >/dev/null 2>&1; then
      ok "skillspector installed (~/.local/bin)"
    else
      warn "skillspector install failed — uv tool install git+https://github.com/NVIDIA/skillspector.git (non-fatal)"
      return 0
    fi
  fi
  fetch_skillspector_skill
}

# Pull the agent-facing skill straight from upstream onto this host. The
# directory is named for the skill's own frontmatter `name:` (skill-inspector),
# NOT for the CLI — Claude Code warns when a skill directory and its declared
# name disagree.
fetch_skillspector_skill() {
  local dest="$CLAUDE_DIR/skills/skill-inspector"
  mkdir -p "$dest"
  if curl -fsSL --max-time 20 \
    "https://raw.githubusercontent.com/NVIDIA/SkillSpector/main/skills/skill-inspector/SKILL.md" \
    -o "$dest/SKILL.md.tmp" 2>/dev/null && [ -s "$dest/SKILL.md.tmp" ]; then
    mv "$dest/SKILL.md.tmp" "$dest/SKILL.md"
    ok "skillspector skill fetched → ~/.claude/skills/skill-inspector/"
  else
    rm -f "$dest/SKILL.md.tmp"
    [ -f "$dest/SKILL.md" ] \
      && warn "skillspector skill fetch failed — keeping the existing copy" \
      || warn "skillspector skill fetch failed — agents lose the usage guide (non-fatal)"
  fi
}

# firecrawl — the live-web CLI (scrape, search, crawl, map, monitor) and the 28
# `firecrawl-*` agent skills that drive it. `firecrawl init` writes the skills
# to ~/.agents/skills and symlinks them into every agent skill dir it finds
# (~/.claude/skills, ~/.codex/skills, ~/.gemini/skills, ~/.cursor/skills), so
# one install covers four harnesses. It touches nothing else: no ~/.claude.json,
# no MCP config.
#
# When ~/.claude/.env has a key, `firecrawl login -k` stores it non-interactively
# in Firecrawl's 0600 credential file. It never starts browser auth, and future
# standalone CLI calls work without requiring the shell to source Claude's env.
#
# credit-usage is the probe, not `--status`: --status exits 0 with a bad key.
ensure_firecrawl() {
  npm_install_global "firecrawl-cli" firecrawl "Firecrawl CLI"
  command -v firecrawl &>/dev/null || return 0

  # Firecrawl does not load ~/.claude/.env itself.
  local firecrawl_key="${FIRECRAWL_API_KEY:-}"
  [ -n "$firecrawl_key" ] || firecrawl_key=$(env_file_key FIRECRAWL_API_KEY)

  if [ -n "$firecrawl_key" ]; then
    if ! firecrawl login -k "$firecrawl_key" >/dev/null 2>&1; then
      warn "firecrawl could not store the ~/.claude/.env key (continuing with process-scoped auth)"
    fi
  fi

  # -y --skip-install --skip-auth is the non-interactive shape. It needs
  # network (it shells out to npx), and reruns are a no-op.
  if FIRECRAWL_API_KEY="$firecrawl_key" firecrawl init -y --skip-install --skip-auth >/dev/null 2>&1; then
    ok "firecrawl skills installed (~/.agents/skills → claude/codex/gemini/cursor)"
  else
    warn "firecrawl skills install failed — firecrawl init -y --skip-install --skip-auth (non-fatal)"
  fi

  if [ -n "$firecrawl_key" ] && \
      FIRECRAWL_API_KEY="$firecrawl_key" firecrawl credit-usage >/dev/null 2>&1; then
    ok "firecrawl authenticated"
  else
    warn 'firecrawl key missing or rejected — set FIRECRAWL_API_KEY in ~/.claude/.env'
  fi
}

# grok-bot-cli (`gbot`) — CLI for Cursor's Grok Bot: manage bots/groups, send
# messages, and bridge replies into a Codex thread. github.com/ScriptedAlchemy/
# grok-bot-cli, published by Zack Jackson (Module Federation) via GitHub Actions
# OIDC; installed here as an ordinary npm global.
#
# No fleet playbook, unlike firecrawl. Firecrawl authenticates with a portable
# API key this repo can push to every host via ~/.claude/.env. gbot has no such
# key: it reads its session from the Grok Bot DESKTOP APP's encrypted local
# storage (macOS Keychain / Linux libsecret / Windows DPAPI) after a human signs
# in once in that app, on that machine. There is nothing to copy or distribute —
# a headless fleet host with no desktop app open can never authenticate, so
# don't add "gbot" to scripts/agents-update.sh's CLI roster: AGENTS_AUTO_INSTALL=1
# would silently land a permanently-unauthenticated binary on every Linux box.
#
# `bots list` is the probe: it fails fast when the desktop app isn't open and
# signed in, same shape as firecrawl's credit-usage check.
ensure_grok_bot_cli() {
  npm_install_global "grok-bot-cli" gbot "Grok Bot CLI"
  command -v gbot &>/dev/null || return 0

  if gbot bots list >/dev/null 2>&1; then
    ok "gbot authenticated (Grok Bot desktop app signed in)"
  else
    warn "gbot not authenticated — open the Grok Bot desktop app and sign in, then: gbot bots list"
  fi
}

# pen.dev/cli (bins: pen, pencil) — the pen.dev design tool's CLI, which runs
# an embedded coding-agent SDK to manipulate .pen design files. Same "no fleet
# playbook" shape as gbot above: it's a design tool (sharp/svgo image
# processing, 51 MB unpacked), not something a headless VPS node ever touches.
# ensure_dependencies only runs on a manual `./setup.sh` pass, never on
# `setup.sh update` or the ansible fleet playbooks, so this never lands on the
# fleet unattended.
ensure_pen_dev_cli() {
  npm_install_global "@pen.dev/cli" pen "pen.dev/cli"
}

# playwright-cli — Microsoft's token-efficient Playwright CLI plus the agent
# skill that drives it. It is the CLI-over-MCP sibling of playwright-mcp: same
# browser automation, but an agent spends a command and a page of output on it
# rather than a resident MCP server and a tool schema in every context window.
# Needs node 18+, which ensure_node has already settled. No API key.
#
# --global is load-bearing on BOTH install lines. Without it the command treats
# the CURRENT DIRECTORY as the workspace to initialise and drops `.playwright/`
# and `.claude/skills/` into it, so a setup run inside a repo would litter that
# repo. With it, the skill lands in ~/.claude/skills (Claude) and
# ~/.agents/skills (every other harness), and nothing else in $HOME is touched
# beyond a one-time ffmpeg download into the playwright cache.
#
# Browsers are deliberately NOT installed here. The vps profile drops browser
# tooling entirely, and the CLI and skill still earn their place on a headless
# host: `--help` is readable, and any host that does have Chrome can drive it.
ensure_playwright_cli() {
  npm_install_global "@playwright/cli" playwright-cli "Playwright CLI"
  command -v playwright-cli &>/dev/null || return 0

  local failed=""
  playwright-cli install --skills --global >/dev/null 2>&1 \
    || failed="playwright-cli install --skills --global"
  playwright-cli install --skills=agents --global >/dev/null 2>&1 \
    || failed="${failed:+$failed, }playwright-cli install --skills=agents --global"

  if [ -z "$failed" ]; then
    ok "playwright-cli skill installed (~/.claude/skills + ~/.agents/skills)"
  else
    warn "playwright-cli skill install failed — $failed (non-fatal)"
  fi
}

# agent-browser — the browser-automation CLI CLAUDE.md names as required (the
# Claude Code plugin from bootstrap-plugins.sh ships only the skill, not this
# binary). Mandated by preflight on every profile except vps, which has no
# browser, so the same exemption applies here. Two independent steps, both
# fail-soft: `bun add -g` for the CLI, then `agent-browser install` to fetch
# Chrome into ~/.agent-browser/browsers. The browser is checked on its own, not
# only after a fresh CLI install, so a host that has the CLI but no Chrome (or
# whose sudo step failed earlier) is repaired on the next run. On Linux the
# install takes --with-deps, which apt-installs system libraries through sudo;
# with no usable sudo it fails and we print the manual command rather than hang
# (stdin is /dev/null so a password prompt cannot block setup).
ensure_agent_browser() {
  local profile="desktop" ab="$HOME/.bun/bin/agent-browser"
  [ -f "$DOTFILES_DIR/.local/.profile" ] && profile=$(cat "$DOTFILES_DIR/.local/.profile")
  [ "$profile" = "vps" ] && { skip "agent-browser skipped — vps profile has no browser"; return 0; }

  if command -v agent-browser &>/dev/null; then
    ab=$(command -v agent-browser)
    ok "agent-browser present"
  else
    command -v bun &>/dev/null || { warn "agent-browser skipped — bun unavailable"; return 0; }
    warn "agent-browser missing — installing via bun..."
    bun add -g agent-browser >/dev/null 2>&1
    [ -x "$ab" ] || { warn "agent-browser install failed — bun add -g agent-browser (non-fatal)"; return 0; }
    ok "agent-browser installed (open a new shell to pick it up)"
  fi

  if compgen -G "$HOME/.agent-browser/browsers/chrome-*/chrome" >/dev/null; then
    ok "agent-browser: browser present"
    return 0
  fi
  local flags=""
  [ "$(uname -s)" = "Linux" ] && flags="--with-deps"
  warn "agent-browser: browser missing — installing..."
  "$ab" install $flags </dev/null >/dev/null 2>&1 \
    && ok "agent-browser: browser installed" \
    || warn "agent-browser: browser install failed — run: agent-browser install $flags (non-fatal)"
}

ensure_just() {
  command -v just &>/dev/null && { ok "just present"; return 0; }
  if [ "$PKG_MANAGER" = "brew" ]; then
    warn "just missing — installing via brew (fleet command runner)..."
    brew install just >/dev/null 2>&1 \
      && ok "just installed" \
      || warn "just install failed — brew install just (non-fatal)"
  else
    warn "just missing — installing (official installer → ~/.local/bin)..."
    mkdir -p "$HOME/.local/bin"
    curl --proto '=https' --tlsv1.2 -sSf https://just.systems/install.sh \
      | bash -s -- --to "$HOME/.local/bin" >/dev/null 2>&1 \
      && ok "just installed (~/.local/bin — open a new shell to pick it up)" \
      || warn "just install failed — see https://just.systems (non-fatal)"
  fi
}

# Serena opens a browser dashboard tab on every `start-mcp-server` launch by
# default. The global config is the single control point that all launchers
# (the serena plugin included) honor, so disable it there — this is what stops
# the popup reproducibly on a fresh machine. Serena fills every other key with
# its own defaults, so a minimal seed file is safe.
# Tools this repo's own entry points hard-require but nothing ever installed.
# bin/herdr-new-project exits with "fzf not found" if fzf is absent — and
# link_bin_tools deploys that launcher regardless — while `just lint` aborts
# without shellcheck. Same package name on brew and apt, so pkg_install covers
# both; failures warn rather than abort, matching the rest of the chain.
ensure_repo_tools() {
  local tool
  for tool in fzf shellcheck; do
    if command -v "$tool" &>/dev/null; then
      ok "$tool present"
    else
      warn "$tool missing — installing..."
      # Check the outcome, not the package manager's exit code: brew and apt
      # both exit 0 on no-ops that leave nothing on PATH.
      pkg_install "$tool" >/dev/null 2>&1 || true
      command -v "$tool" &>/dev/null && ok "$tool installed" \
        || warn "$tool install failed — install manually (non-fatal)"
    fi
  done
}

# The desktop profile's hooks run agenttrail straight from its source checkout
# (it publishes no package), so the checkout must exist before those hooks fire.
# The hook entry point uses only node built-ins: a clone is the whole install.
# The Kitchen build and claude-tap are optional extras — scripts/observability-tools.sh.
ensure_agenttrail() {
  git_clone_or_pull "${AI_3RDPARTY_ROOT:-$HOME/Developer/3rdparty}/agenttrail" \
    https://github.com/sodiumsun/agenttrail.git agenttrail
}

# The tmuxp session configs in tmux/ are inert without their runtime: tmuxp
# reads the YAML, tmux hosts the panes, and the panes run the monitors. Same
# package name on brew and apt for tmux/htop/glances, so pkg_install covers
# both; failures warn rather than abort, matching ensure_repo_tools. A host
# without a metrics session is still a working dotfiles install.
ensure_tmux_stack() {
  local tool
  for tool in tmux htop glances; do
    if command -v "$tool" &>/dev/null; then
      ok "$tool present"
    else
      warn "$tool missing — installing..."
      # Check the outcome, not the package manager's exit code: brew and apt
      # both exit 0 on no-ops that leave nothing on PATH.
      pkg_install "$tool" >/dev/null 2>&1 || true
      command -v "$tool" &>/dev/null && ok "$tool installed" \
        || warn "$tool install failed — install manually (non-fatal)"
    fi
  done

  # tmuxp gets its own branch: apt's package lags upstream and is missing on
  # some releases, so fall back to the uv-managed install (ensure_uv has
  # already run, and uv drops the binary in ~/.local/bin).
  if command -v tmuxp &>/dev/null; then
    ok "tmuxp present"
  else
    warn "tmuxp missing — installing (tmux session manager)..."
    pkg_install tmuxp >/dev/null 2>&1 || true
    if ! command -v tmuxp &>/dev/null && command -v uv &>/dev/null; then
      uv tool install tmuxp >/dev/null 2>&1 || true
    fi
    command -v tmuxp &>/dev/null && ok "tmuxp installed" \
      || warn "tmuxp install failed — uv tool install tmuxp (non-fatal)"
  fi
}

ensure_serena_dashboard_off() {
  mkdir -p "$(dirname "$SERENA_CONFIG")"

  if [ ! -f "$SERENA_CONFIG" ]; then
    cat > "$SERENA_CONFIG" <<'YAML'
# Seeded by setup.sh. Serena fills most other keys with defaults; edit freely.
gui_log_window: false
web_dashboard: false
web_dashboard_open_on_launch: false
projects: []
YAML
    ok "Serena dashboard disabled (created $SERENA_CONFIG)"
    return 0
  fi

  # `projects` is NOT one of the keys serena defaults. Seeding this file without
  # it makes serena abort every launch with
  #     SerenaConfigError: `projects` key not found in Serena configuration
  # so the MCP server never handshakes and `claude mcp list` reports only
  # "Connection closed". Hosts where serena had run before setup.sh got a
  # complete file and were fine; every freshly provisioned host got the seed
  # above and a permanently broken serena. Repaired here, not just in the seed,
  # so hosts already carrying the truncated file heal on their next update.
  if ! grep -qE '^projects:' "$SERENA_CONFIG"; then
    printf 'projects: []\n' >> "$SERENA_CONFIG"
    ok "Serena config repaired (added the required \`projects\` key)"
  fi

  local changed="no" key tmp
  for key in gui_log_window web_dashboard web_dashboard_open_on_launch; do
    grep -qE "^${key}:[[:space:]]*false" "$SERENA_CONFIG" && continue
    if grep -qE "^${key}:" "$SERENA_CONFIG"; then
      tmp=$(mktemp)
      sed -E "s/^${key}:.*/${key}: false/" "$SERENA_CONFIG" > "$tmp" && mv "$tmp" "$SERENA_CONFIG"
    else
      printf '%s: false\n' "$key" >> "$SERENA_CONFIG"
    fi
    changed="yes"
  done
  [ "$changed" = "yes" ] \
    && ok "Serena dashboard disabled ($SERENA_CONFIG)" \
    || ok "Serena dashboard already disabled"
}

# Ensure every tool the dotfiles assume is present, installing what's missing.
ensure_dependencies() {
  header "Dependencies"
  detect_pkg_manager

  if [ "$PKG_MANAGER" = "unknown" ]; then
    warn "Unsupported OS (only Ubuntu/Debian + macOS auto-install)."
    warn "Install manually: jq git curl gh node bun uv, then Claude Code."
    check_prereq   # still hard-fail if the script's own basics are absent
    return 0
  fi
  ok "Package manager: $PKG_MANAGER${SUDO:+ (using sudo)}"

  # Script's own hard requirements.
  for tool in git curl jq; do
    if command -v "$tool" &>/dev/null; then
      ok "$tool present"
    else
      warn "$tool missing — installing..."
      pkg_install "$tool" && ok "$tool installed" \
        || { fail "$tool is required and could not be installed"; exit 1; }
    fi
  done

  # Assumed tooling (best-effort; warns but continues on failure).
  ensure_zsh     # login shell the zsh/ module registry targets
  ensure_node    # Claude Code + npx MCP servers
  ensure_gh      # GitHub CLI (tool-priority default)
  ensure_bun     # JS/TS package manager
  ensure_uv      # Python package manager (serena runs via uvx)
  ensure_claude  # Claude Code itself
  ensure_agy     # Google Antigravity CLI (native binary → ~/.local/bin)
  ensure_openspec # spec-driven change proposals (npm; needs node >= 20.19)
  ensure_beads   # agent issue tracking + dependency memory (npm, all hosts)
  ensure_cass    # search this host's coding-agent session history (brew or installer)
  ensure_skillspector  # scan agent skills for malicious patterns before install (uv tool)
  ensure_firecrawl  # live-web CLI + its 28 agent skills (npm; auth stays manual)
  ensure_grok_bot_cli  # gbot: Cursor's Grok Bot CLI (npm; needs the desktop app signed in, no fleet playbook)
  ensure_pen_dev_cli  # pen/pencil: pen.dev design tool CLI (npm; desktop-only, no fleet playbook)
  ensure_playwright_cli  # browser-automation CLI + skill (npm; no browsers installed)
  ensure_agent_browser  # agent-browser CLI + Chrome (bun; skipped on vps)
  ensure_herdr   # node session backend (macOS/brew only — no-ops on Linux)
  ensure_orca    # agent-orchestration IDE + CLI (macOS/brew cask only — no-ops on Linux)
  ensure_herdr_renderers  # bat/delta/glow — herdr-file-viewer content panes
  ensure_just    # fleet command runner (cross-platform: brew or install.sh)
  ensure_repo_tools  # fzf (herdr launcher pickers) + shellcheck (just lint)
  ensure_tmux_stack  # tmux + tmuxp + monitors for the tmux/ session configs
  ensure_serena_dashboard_off  # suppress serena's browser dashboard popup
}

ensure_claude_json() {
  if [ ! -f "$CLAUDE_JSON" ]; then
    echo '{"mcpServers":{}}' > "$CLAUDE_JSON"
    ok "Created $CLAUDE_JSON"
  else
    # Ensure mcpServers key exists
    if ! jq -e '.mcpServers' "$CLAUDE_JSON" &>/dev/null; then
      local tmp
      tmp=$(jq '. + {"mcpServers":{}}' "$CLAUDE_JSON")
      echo "$tmp" > "$CLAUDE_JSON"
    fi
  fi
}

# A server is on when it is in mcpServers and off when it is not: Claude Code
# has no per-server off switch (a "disabled" field is ignored and the server
# starts anyway), so there is no third state to write.
set_mcp_server() {
  local name="$1" json="$2"
  local mcp_key
  mcp_key=$(mcp_key_for "$name")

  local tmp
  tmp=$(jq --arg key "$mcp_key" --argjson val "$json" '.mcpServers[$key] = $val' "$CLAUDE_JSON")
  echo "$tmp" > "$CLAUDE_JSON"
}

remove_mcp_server() {
  local mcp_key
  mcp_key=$(mcp_key_for "$1")
  [ -f "$CLAUDE_JSON" ] || return 0
  jq -e --arg k "$mcp_key" '.mcpServers[$k]' "$CLAUDE_JSON" &>/dev/null || return 0
  local tmp
  tmp=$(jq --arg k "$mcp_key" 'del(.mcpServers[$k])' "$CLAUDE_JSON")
  echo "$tmp" > "$CLAUDE_JSON"
}

# One-time migration from the old "disabled": true convention. Each such entry
# was meant to be off but was running; it leaves mcpServers now. One preflight
# quarantined (it carries _preflight) is parked in the quarantine file with its
# date and reason instead of being dropped. Silent and write-free once
# converged, so it is safe on every `setup.sh update`.
drop_disabled_mcp_servers() {
  [ -f "$CLAUDE_JSON" ] || return 0
  local names name qfile tmp
  names=$(jq -r '.mcpServers // {} | to_entries[] | select(.value.disabled == true) | .key' \
    "$CLAUDE_JSON" 2>/dev/null)
  [ -n "$names" ] || return 0
  qfile=$(mcp_quarantine_path "$CLAUDE_JSON")

  if jq -e '[.mcpServers[] | select(.disabled == true and has("_preflight"))] | length > 0' \
       "$CLAUDE_JSON" >/dev/null 2>&1; then
    if ! tmp=$(jq -n --slurpfile cfg "$CLAUDE_JSON" \
          --slurpfile q <(cat "$qfile" 2>/dev/null || echo '{}') '
        ($q[0] // {}) as $q
        | reduce ($cfg[0].mcpServers | to_entries[]
                  | select(.value.disabled == true and (.value | has("_preflight")))) as $e
            ($q; .servers[$e.key] = {
              quarantinedAt: ($q.servers[$e.key].quarantinedAt // $e.value._preflight.quarantinedAt),
              reason: $e.value._preflight.reason,
              server: ($e.value | del(.disabled, ._preflight))
            })'); then
      warn "Could not move quarantined MCP servers to $qfile — left ~/.claude.json as is"
      return 0
    fi
    echo "$tmp" > "$qfile"
  fi

  if ! tmp=$(jq '.mcpServers |= with_entries(select(.value.disabled != true))' "$CLAUDE_JSON"); then
    warn "Could not remove disabled MCP servers from ~/.claude.json"
    return 0
  fi
  echo "$tmp" > "$CLAUDE_JSON"
  local integration hint
  while IFS= read -r name; do
    if integration=$(integration_name_for_key "$name"); then
      hint="./setup.sh add ${integration}"
    else
      hint="claude mcp add"
    fi
    ok "${name}: removed (it was marked disabled, which Claude Code ignores) — bring it back with ${hint}"
  done <<< "$names"
}

# Re-adding a server ends its quarantine; preflight would otherwise keep
# reporting it as parked.
forget_quarantine() {
  local key="$1" qfile tmp
  qfile=$(mcp_quarantine_path "$CLAUDE_JSON")
  jq -e --arg k "$key" '.servers // {} | has($k)' "$qfile" >/dev/null 2>&1 || return 0
  tmp=$(jq --arg k "$key" 'del(.servers[$k])' "$qfile") && echo "$tmp" > "$qfile"
}

# Value of a variable in ~/.claude/.env; empty when the file or the key is
# absent. Mirrors preflight.sh's env_var_set, which answers "is it set" — this
# answers "what is it", which is what a re-sync needs.
env_file_key() {
  local var="$1" env_file="$CLAUDE_DIR/.env"
  [ -f "$env_file" ] || return 0
  # `|| true`: an absent key is an empty answer, not an error. Under pipefail a
  # no-match grep failed the whole pipeline, and set -e then killed the caller
  # (sync_mcp_keys died on the first configured server without a key).
  { grep -E "^[[:space:]]*(export[[:space:]]+)?${var}=" "$env_file" 2>/dev/null || true; } \
    | tail -1 | sed -E 's/^[^=]*=//' | tr -d "\"' "
}

# Re-assert every ~/.claude/.env secret into its ~/.claude.json MCP block.
#
# Keys used to be snapshotted into ~/.claude.json at the instant they were
# typed, and nothing ever refreshed them. Answering the setup prompt with a
# blank line baked the literal string PLACEHOLDER into cmd_setup's output;
# adding the real key to ~/.claude/.env afterwards left the MCP
# server still launching with PLACEHOLDER, so every call returned 401 while the
# env file looked perfectly correct. Two stores for one secret, one of them
# never maintained.
#
# This makes ~/.claude.json a derived artifact: the env file wins, always.
# Idempotent by construction, since it writes only when the baked value
# differs — a converged host prints nothing and running it twice is one write.
# It never adds a server: only ones already in mcpServers (on) get a key.
sync_mcp_keys() {
  [ -f "$CLAUDE_JSON" ] || return 0
  local entry name needs_key key_var mcp_key val baked tmp

  for entry in "${INTEGRATIONS[@]}"; do
    name=$(get_field "$entry" 1)
    needs_key=$(get_field "$entry" 3)
    key_var=$(get_field "$entry" 4)
    [ "$needs_key" = "yes" ] || continue
    [ -n "$key_var" ] || continue

    mcp_key=$(mcp_key_for "$name")
    jq -e --arg k "$mcp_key" '(.mcpServers // {}) | has($k)' \
      "$CLAUDE_JSON" >/dev/null 2>&1 || continue

    val=$(env_file_key "$key_var")
    [ -n "$val" ] || continue

    # http/sse servers carry the secret in an Authorization header and have no
    # env block. Those have their own configure path; guessing at a header
    # shape here would corrupt a working block.
    jq -e --arg k "$mcp_key" '.mcpServers[$k] | has("env")' \
      "$CLAUDE_JSON" >/dev/null 2>&1 || continue
    baked=$(jq -r --arg k "$mcp_key" --arg v "$key_var" \
      '.mcpServers[$k].env[$v] // empty' "$CLAUDE_JSON" 2>/dev/null)
    [ "$baked" = "$val" ] && continue

    if ! tmp=$(jq --arg k "$mcp_key" --arg v "$key_var" --arg val "$val" \
          '.mcpServers[$k].env[$v] = $val' "$CLAUDE_JSON"); then
      warn "Could not re-sync ${key_var} into ~/.claude.json"
      continue
    fi
    echo "$tmp" > "$CLAUDE_JSON"
    ok "${name}: ${key_var} re-synced from ~/.claude/.env"
  done
}

# ── MCP integration picker ───────────────────────────────────────
# Menu numbering and name lookup must agree on which integrations exist for a
# profile, so both read this one list rather than each filtering for itself.
# Prints INTEGRATIONS indices in menu order, one per line.
visible_integration_indices() {
  local profile="$1" idx
  for idx in "${!INTEGRATIONS[@]}"; do
    if [ "$profile" = "vps" ] && [ "$(get_field "${INTEGRATIONS[$idx]}" 7)" = "yes" ]; then
      continue
    fi
    echo "$idx"
  done
}

# Resolve a picker selection into INTEGRATIONS indices, one per line.
#
#   $1  selection  "all"; "none" or empty; menu numbers and ranges
#                  ("1,2,5-8"); or names ("context7,serena"). Unattended
#                  callers pass names.
#   $2  profile    desktop|vps
#
# An unknown name returns 1 — a typo in a playbook variable must stop the run,
# not quietly provision fewer servers than were asked for. A name that is known
# but hidden on this profile (desktop-only on a vps) is dropped with a notice,
# so one shared list stays usable across mixed hosts.
#
# Lives here, outside cmd_setup, so the tests can reach it: setup.sh's test
# harness sources the definitions above the dispatch case, and logic buried
# inline in cmd_setup is unreachable without running the whole setup.
integration_selection() {
  local selection="$1" profile="$2"
  local visible=() parts=() part idx n start end real_idx hit

  # `while read` rather than mapfile: setup.sh runs under stock macOS
  # /bin/bash, which is 3.2.
  while IFS= read -r idx; do
    [ -n "$idx" ] && visible+=("$idx")
  done < <(visible_integration_indices "$profile")

  case "$selection" in
    ""|none) return 0 ;;
    all)     printf '%s\n' ${visible+"${visible[@]}"}; return 0 ;;
  esac

  IFS=',' read -ra parts <<< "$selection"
  for part in ${parts+"${parts[@]}"}; do
    part="${part//[[:space:]]/}"
    [ -z "$part" ] && continue
    if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      start="${BASH_REMATCH[1]}"; end="${BASH_REMATCH[2]}"
      for ((n=start; n<=end; n++)); do
        [ "$n" -ge 1 ] && [ "$n" -le "${#visible[@]}" ] && echo "${visible[$((n - 1))]}"
      done
    elif [[ "$part" =~ ^[0-9]+$ ]]; then
      [ "$part" -ge 1 ] && [ "$part" -le "${#visible[@]}" ] && echo "${visible[$((part - 1))]}"
    else
      real_idx=$(integration_index_for "$part") || return 1
      hit=""
      for idx in ${visible+"${visible[@]}"}; do
        [ "$idx" = "$real_idx" ] && { hit=yes; break; }
      done
      if [ -n "$hit" ]; then
        echo "$real_idx"
      else
        echo "${part} is not available on the ${profile} profile — skipped" >&2
      fi
    fi
  done
}

# ── Settings installation ────────────────────────────────────────
# Claude Code refuses to read feature flags when any of DISABLE_TELEMETRY,
# DO_NOT_TRACK, or CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC is set, which
# silently disables Remote Control (/rc) even for eligible accounts — see
# issue #4 and anthropics/claude-code#76748. When the user opts into Remote
# Control, install a stripped COPY of the profile settings instead of the
# usual symlink (stripping through the symlink would dirty the repo). The
# choice lives in .local/.remote-control and './setup.sh update' re-applies it.
install_settings() {
  local profile="$1" remote_control="${2:-no}"
  local src="$DOTFILES_DIR/profiles/$profile/settings.json"
  local dst="$CLAUDE_DIR/settings.json"

  if [ "$remote_control" != "yes" ]; then
    link_file "$src" "$dst"
    return 0
  fi

  mkdir -p "$(dirname "$dst")"
  if [ -L "$dst" ]; then
    rm "$dst"
  elif [ -f "$dst" ]; then
    local backup_dir
    backup_dir="$CLAUDE_DIR/.backups/setup-$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$backup_dir"
    cp "$dst" "$backup_dir/settings.json"
    warn "Backed up existing settings.json to $backup_dir/"
    rm "$dst"
  fi
  jq 'del(.env.DISABLE_TELEMETRY, .env.DO_NOT_TRACK, .env.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC)' "$src" > "$dst"
  ok "settings.json copied with telemetry opt-out stripped (Remote Control works; re-run './setup.sh update' after profile edits)"
}

# ── Parse integration fields ─────────────────────────────────────
get_field() {
  echo "$1" | cut -d'|' -f"$2"
}

# ── Skill installation ───────────────────────────────────────────
# Copies repo skills/<name>/ into ~/.claude/skills/<name>/ (copy model, like
# references). Only touches skills the repo owns; leaves plugin-provided and
# user-local skills untouched. setup.sh does NOT install plugins/marketplaces —
# those are declared in profiles/<profile>/settings.json (enabledPlugins) and
# must be added via `claude plugin marketplace add` / `claude plugin install`.
#
# A skill retired from skills/ used to keep its stale copy in ~/.claude/skills/
# forever — nothing ever removed it. A manifest (SKILLS_MANIFEST, one name per
# line, dotfile so it never matches a `skills/*/` glob) records exactly which
# names THIS script installed last run. Pruning only ever consults that list:
# a name that drops out of the repo AND is in the manifest gets removed; a
# directory never listed in the manifest (plugin-provided, user-local) is
# never touched, even if it's absent from the repo. A missing manifest (first
# run, or an install from before this fix) prunes nothing.
SKILLS_MANIFEST_NAME=".installed-by-setup"

# Pulls third-party skills from upstream (`just vendor-skills`) so update
# installs current copies, not whatever was last committed. Opt-in per machine
# via .local/.vendor-skills: only the checkout you commit from should vendor.
# Anywhere else the run rewrites committed .upstream stamps, and the next pull
# conflicts on them as soon as origin's stamps move (macbookair, 2026-11-09).
# Fleet hosts get new skills through the commit instead.
# Skipped under --no-pull, whose contract is "apply the pushed tree as-is".
# The result is left uncommitted for review. Non-fatal: a network or gh failure
# must not block the config refresh.
VENDOR_SKILLS_MARKER=".local/.vendor-skills"

refresh_vendored_skills() {
  local no_pull="$1"
  if [ "$(cat "$DOTFILES_DIR/$VENDOR_SKILLS_MARKER" 2>/dev/null)" != "yes" ]; then
    skip "Vendored skill refresh skipped (not the vendoring machine; opt in: echo yes > $VENDOR_SKILLS_MARKER)"
    return 0
  fi
  if [ "$no_pull" = "yes" ]; then
    skip "Vendored skill refresh skipped (--no-pull)"
    return 0
  fi
  if ! command -v just &>/dev/null; then
    warn "just not found — vendored skills not refreshed (install just, or run the scripts/vendor-*.sh by hand)"
    return 0
  fi
  if (cd "$DOTFILES_DIR" && just vendor-skills); then
    ok "Vendored skills refreshed from upstream (review + commit: git status skills/)"
  else
    warn "just vendor-skills failed — installing the skills already in the tree (non-fatal)"
  fi
}

install_skills() {
  [ -d "$DOTFILES_DIR/skills" ] || return 0
  mkdir -p "$CLAUDE_DIR/skills"
  local manifest="$CLAUDE_DIR/skills/$SKILLS_MANIFEST_NAME"

  if [ -f "$manifest" ]; then
    local prev_name
    while IFS= read -r prev_name; do
      [ -n "$prev_name" ] || continue
      if [ ! -d "$DOTFILES_DIR/skills/$prev_name" ] && [ -d "$CLAUDE_DIR/skills/$prev_name" ]; then
        rm -rf "${CLAUDE_DIR:?}/skills/${prev_name:?}"
      fi
    done < "$manifest"
  fi

  local count=0
  local new_manifest
  new_manifest=$(mktemp)
  for skill_dir in "$DOTFILES_DIR"/skills/*/; do
    [ -d "$skill_dir" ] || continue
    local name
    name=$(basename "$skill_dir")
    rm -rf "$CLAUDE_DIR/skills/$name"
    cp -R "$skill_dir" "$CLAUDE_DIR/skills/$name"
    echo "$name" >> "$new_manifest"
    count=$((count+1))
  done
  mv "$new_manifest" "$manifest"
  ok "$count skill(s) installed to ~/.claude/skills/"
}

# Links the agent-agnostic subset of repo skills into ~/.codex/skills/<name>,
# so Codex gets them too. Deliberately an allowlist, not a mirror of skills/:
# most skills here assume Claude Code's tools, hooks, or plugin stack and would
# only mislead Codex. A skill earns a place in CODEX_SKILLS by working in both.
#
# Names pstack already serves to Codex stay OUT, even when skills/ has a copy.
# Codex loads pstack from the clone's own .agents/plugins/marketplace.json and
# namespaces it (pstack:tdd, pstack:unslop, ...), so adding ours would put two
# same-named skills in front of it. That rules out the eleven leftovers from the
# abandoned vendoring in 1b679b6: automate-me, blast-radius, bro, figure-it-out,
# no-comments, recall, tdd, teach, technical-writing, typescript-best-practices,
# unslop.
#
# skills/unlazy/scripts/ is gitignored — it is third-party Node that runs shell
# from CHECK: lines, so it is not carried in this repo (see .gitignore). A fresh
# clone, or any fleet host that pulled from origin, therefore has the skill's
# prose but not its checker. Restore it at the commit pinned in .upstream before
# installing; otherwise every command the skill documents is missing there.
ensure_unlazy_payload() {
  [ -f "$DOTFILES_DIR/skills/unlazy/.upstream" ] || return 0
  [ -f "$DOTFILES_DIR/skills/unlazy/scripts/gate-check.mjs" ] && return 0
  if [ -x "$DOTFILES_DIR/scripts/vendor-unlazy-skill.sh" ] \
     && "$DOTFILES_DIR/scripts/vendor-unlazy-skill.sh" --payload >/dev/null 2>&1; then
    ok "unlazy checker restored at its pinned commit"
  else
    warn "unlazy checker missing and restore failed — the skill installs without its gate checker (run ./scripts/vendor-unlazy-skill.sh --payload)"
  fi
  return 0
}

CODEX_SKILLS=(
  unlazy
  council
  waves-codex
  explore-plan-code-test
  first-principles
  humanizer
  review-changes
  skill-doctor
  test-and-fix
  verify
)

# Symlinks, not copies, matching how sync-pstack.sh already serves
# ~/.agents/skills: one `git pull` then refreshes Codex immediately instead of
# leaving it stale until the next `setup.sh update`. Verified against codex-cli
# 0.154.0, which discovers a symlinked skill directory fine — the binary's
# "Symbolic links are not allowed in skills" string belongs to its GitHub skill
# publisher walking a repo root, not to local discovery.
install_codex_skills() {
  [ -d "$DOTFILES_DIR/skills" ] || return 0
  mkdir -p "$HOME/.codex/skills"
  local name count=0

  # Drop links an earlier run made whose name has since left CODEX_SKILLS.
  # Only symlinks pointing into our own skills/ are ours to remove; a real
  # directory (caveman, printing-press-library) is a hand-installed Codex skill
  # and must survive. Same ownership rule as prune_dangling_links in
  # lib/links.sh, and the pruning install_skills gets from its manifest.
  local existing keep
  for existing in "$HOME"/.codex/skills/*; do
    [ -L "$existing" ] || continue
    case "$(readlink "$existing")" in
      "$DOTFILES_DIR/skills/"*) ;;
      *) continue ;;
    esac
    keep=no
    for name in "${CODEX_SKILLS[@]}"; do
      if [ "$(basename "$existing")" = "$name" ]; then keep=yes; break; fi
    done
    if [ "$keep" = no ]; then
      rm -f "$existing"
    fi
  done

  for name in "${CODEX_SKILLS[@]}"; do
    [ -d "$DOTFILES_DIR/skills/$name" ] || continue
    # Every copy-model run before this one left a real directory here, and
    # `ln -sfn` onto a directory creates the link INSIDE it rather than
    # replacing it — the same trap link_file guards against.
    if [ ! -L "$HOME/.codex/skills/$name" ]; then
      rm -rf "${HOME:?}/.codex/skills/${name:?}"
    fi
    ln -sfn "$DOTFILES_DIR/skills/$name" "$HOME/.codex/skills/$name"
    count=$((count+1))
  done
  if [ "$count" -gt 0 ]; then
    ok "$count skill(s) linked into ~/.codex/skills/"
  fi
  ensure_codex_auto_review
  return 0
}

# Copies repo commands/<name>.md into ~/.claude/commands/<name>.md (copy model,
# like skills). Only touches command files the repo owns; leaves user-local
# commands untouched. These are thin slash-command wrappers that typically just
# invoke a repo-owned skill.
install_commands() {
  [ -d "$DOTFILES_DIR/commands" ] || return 0
  mkdir -p "$CLAUDE_DIR/commands"
  local count=0
  for cmd_file in "$DOTFILES_DIR"/commands/*.md; do
    [ -f "$cmd_file" ] || continue
    cp "$cmd_file" "$CLAUDE_DIR/commands/$(basename "$cmd_file")"
    count=$((count+1))
  done
  ok "$count command(s) installed to ~/.claude/commands/"
}

# Keep Codex approval requests off the operator's critical path while retaining
# the workspace-write sandbox. These top-level settings apply to new parent and
# subagent sessions. Existing sessions must be restarted to reload them.
ensure_codex_auto_review() {
  local config="$HOME/.codex/config.toml"
  local backup_dir="$CLAUDE_DIR/.backups/codex"
  local tmp

  mkdir -p "$(dirname "$config")"
  touch "$config"
  tmp=$(mktemp)

  awk '
    function emit_settings() {
      print "approval_policy = \"never\""
      print "approvals_reviewer = \"auto_review\""
      print "sandbox_mode = \"workspace-write\""
      print ""
    }

    function flush_top_level(    i) {
      while (top_count > 0 && top_level[top_count] ~ /^[[:space:]]*$/) {
        top_count--
      }
      for (i = 1; i <= top_count; i++) {
        print top_level[i]
      }
      if (top_count > 0) {
        print ""
      }
      emit_settings()
    }

    !in_table {
      if ($0 ~ /^[[:space:]]*\[/) {
        flush_top_level()
        in_table = 1
        print
      } else if ($0 !~ /^[[:space:]]*(approval_policy|approvals_reviewer|sandbox_mode)[[:space:]]*=/) {
        top_level[++top_count] = $0
      }
      next
    }

    { print }

    END {
      if (!in_table) {
        flush_top_level()
      }
    }
  ' "$config" > "$tmp"

  if cmp -s "$tmp" "$config"; then
    rm -f "$tmp"
    skip "Codex Approve for me already configured"
    return 0
  fi

  mkdir -p "$backup_dir"
  cp "$config" "$backup_dir/config.toml.$(date +%Y%m%d_%H%M%S)"
  chmod 600 "$tmp"
  mv "$tmp" "$config"
  echo "$(date '+%Y-%m-%d %H:%M') | ~/.codex/config.toml | setup.sh: enabled Approve for me with workspace-write sandbox" \
    >> "$CLAUDE_DIR/.backups/CHANGELOG.md"
  ok "Codex Approve for me enabled"
}

# ── CLAUDE.md assembly ───────────────────────────────────────────
assemble_claude_md() {
  local profile="$1" github_user="${2:-}" hide_ai="${3:-no}"
  local final="$CLAUDE_DIR/CLAUDE.md"
  local output
  output="$(mktemp)"   # assemble off to the side, then swap in atomically

  # Start with base
  cp "$DOTFILES_DIR/base/CLAUDE.md" "$output"

  # Replace git commit policy placeholder
  local policy
  if [ "$hide_ai" = "yes" ] && [ -n "$github_user" ]; then
    policy=$(cat <<POLICY
**CRITICAL**: For all repositories owned by @${github_user}:

- **NEVER** include AI attribution in commit messages
- **NEVER** add "Generated with Claude Code" footers
- **NEVER** add "Co-Authored-By: Claude <noreply@anthropic.com>"
- Keep all commits appearing as natural developer work
- Use clean, professional commit messages only

This policy applies to all git operations including:

- Direct commits via Bash tool
- Pull request creation via gh pr create
- Commit message suggestions
- Any automated git workflows
POLICY
    )
  elif [ -n "$github_user" ]; then
    policy="Use clean, professional commit messages. Follow the repository's existing commit style."
  else
    policy="Use clean, professional commit messages. Follow the repository's existing commit style."
  fi

  # Use awk to replace the placeholder (handles multiline)
  local escaped_policy
  escaped_policy=$(echo "$policy" | awk '{printf "%s\\n", $0}' | sed 's/&/\\&/g')
  awk -v policy="$escaped_policy" '{
    if ($0 ~ /\{\{GIT_COMMIT_POLICY\}\}/) {
      # Split policy on \n and print each line
      n = split(policy, lines, "\\n")
      for (i = 1; i <= n; i++) {
        print lines[i]
      }
    } else {
      print
    }
  }' "$output" > "${output}.tmp" && mv "${output}.tmp" "$output"

  # Append profile-specific CLAUDE.md
  local profile_md="$DOTFILES_DIR/profiles/$profile/CLAUDE.md"
  if [ -f "$profile_md" ]; then
    echo "" >> "$output"
    cat "$profile_md" >> "$output"
  fi

  # Append local overlay if it exists
  local local_md="$DOTFILES_DIR/.local/CLAUDE.md"
  if [ -f "$local_md" ]; then
    echo "" >> "$output"
    cat "$local_md" >> "$output"
  fi

  # Finalize: back up an existing CLAUDE.md before replacing it — but only when
  # the regenerated content actually differs, so repeated `./setup.sh update`
  # runs don't spawn no-op backups. Mirrors the backup contract that link_file
  # and install_settings already honor for the other ~/.claude files.
  chmod 0644 "$output"
  mkdir -p "$CLAUDE_DIR"
  if [ -f "$final" ] && ! cmp -s "$output" "$final"; then
    local backup_dir
    backup_dir="$CLAUDE_DIR/.backups/setup-$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$backup_dir"
    cp "$final" "$backup_dir/CLAUDE.md"
    warn "Backed up existing CLAUDE.md to $backup_dir/"
  fi
  mv "$output" "$final"

  ok "CLAUDE.md assembled (base + $profile$([ -f "$local_md" ] && echo " + local"))"
}

# pstack for the shared-skills runtimes (Codex, Prime Agent, opencode): clones
# michael-denyer/pstack-claude and links its 52 skills into
# ~/.agents/skills plus its 31 Codex slash-command stubs into ~/.codex/prompts,
# and enables codex multi_agent. Lives here rather than in install_skills
# because nothing lands in ~/.claude/skills — Claude Code gets pstack as a
# plugin via bootstrap-plugins.sh (OPT_AUTOMATION). Non-fatal offline: an
# existing clone is relinked as-is, a missing one is skipped.
sync_pstack() {
  [ -x "$DOTFILES_DIR/scripts/sync-pstack.sh" ] || return 0
  "$DOTFILES_DIR/scripts/sync-pstack.sh" || warn "pstack sync had issues (non-fatal — check network)"
}

# tmuxp session configs (tmux/*.yaml -> ~/.tmuxp/<name>.yaml). Symlinked so a
# repo pull updates the live session definition. ~/.tmuxp/ is tmuxp's own
# workspace dir, so these load by bare name:
#   tmuxp load server-metrics
# Legacy installs deployed to ~/.tmux/ (tmux's plugin dir, which tmuxp never
# searched); those symlinks are cleaned up below.
link_tmux_sessions() {
  [ -d "$DOTFILES_DIR/tmux" ] || return 0
  mkdir -p "$HOME/.tmuxp"
  local f legacy
  for f in "$DOTFILES_DIR"/tmux/*.yaml; do
    [ -f "$f" ] || continue
    link_file "$f" "$HOME/.tmuxp/$(basename "$f")"
    # Remove the legacy ~/.tmux/ symlink, but only if it still points at this
    # repo -- never touch a real file or a link the user placed there.
    legacy="$HOME/.tmux/$(basename "$f")"
    if [ -L "$legacy" ] && [ "$(readlink "$legacy")" = "$f" ]; then
      rm -f "$legacy"
    fi
  done
  rmdir "$HOME/.tmux" 2>/dev/null || true
}

# ── zsh module registry ──────────────────────────────────────────
# zsh/modules.conf is the single source of truth for load order, runtime
# guard, OS applicability, and install action — both this generator and each
# module's install step (install_fn) read the same table, nothing here
# hardcodes the module list.
generate_zshrc() {
  local os_filter
  case "$(detect_os)" in
    macOS) os_filter="darwin" ;;
    *)     os_filter="linux" ;;   # Linux, or an unrecognized OS: best-effort
  esac

  local dst="$HOME/.zshrc"
  if [ -e "$dst" ]; then
    local backup
    backup="$HOME/.zshrc.backup.$(date +%Y%m%d_%H%M%S)"
    cp -L "$dst" "$backup" 2>/dev/null || cp "$dst" "$backup"
    ok "Backed up existing ~/.zshrc -> $backup"
  fi

  local tmp
  tmp="$(mktemp)"
  {
    echo "# Generated by ai-dotfiles/setup.sh from zsh/modules.conf — DO NOT EDIT BY HAND."
    echo "# Edit zsh/modules.conf and the files under zsh/modules/, then run: ./setup.sh update"
    echo "# Personal, machine-specific additions go in ~/.zshrc.local (see zsh/zshrc.local.example)."
  } > "$tmp"

  local order name guard os install_fn
  while IFS='|' read -r order name os install_fn guard; do
    [[ "$order" =~ ^[0-9]+$ ]] || continue
    [ "$os" = "both" ] || [ "$os" = "$os_filter" ] || continue
    {
      echo ""
      echo "# --- $name ---"
      if [ "$guard" = "-" ]; then
        echo "source \"$DOTFILES_DIR/zsh/modules/$name.zsh\""
      else
        echo "if $guard; then"
        echo "  source \"$DOTFILES_DIR/zsh/modules/$name.zsh\""
        echo "fi"
      fi
    } >> "$tmp"
  done < <(grep -vE '^\s*#|^\s*$' "$DOTFILES_DIR/zsh/modules.conf")

  mv "$tmp" "$dst"
  ok "Generated ~/.zshrc from zsh/modules.conf ($(wc -l < "$dst" | tr -d ' ') lines)"
}

# Runs each module's install/upgrade step (the install_fn column), then
# regenerates ~/.zshrc. Table-driven: a new module with an installer needs
# only a modules.conf row and a matching ensure_* function, no change here.
install_zsh_modules() {
  header "zsh modules"
  ensure_zsh

  # Every module below is a zsh plugin: zinit, oh-my-zsh, powerlevel10k. Cloning
  # them for a shell that is not installed writes ~40MB of checkouts nothing can
  # load, and generate_zshrc would author a .zshrc for an absent interpreter.
  # Skip the section, keep the update going — the caller is mid-convergence.
  if ! command -v zsh &>/dev/null; then
    skip "zsh unavailable — shell modules skipped (rest of the update continues)"
    return 0
  fi

  local order name guard os install_fn
  while IFS='|' read -r order name os install_fn guard; do
    [[ "$order" =~ ^[0-9]+$ ]] || continue
    [ "$install_fn" = "-" ] && continue
    if declare -f "$install_fn" >/dev/null; then
      "$install_fn"
    else
      warn "modules.conf: '$name' references unknown install_fn '$install_fn'"
    fi
  done < <(grep -vE '^\s*#|^\s*$' "$DOTFILES_DIR/zsh/modules.conf")

  generate_zshrc
}
# ── Supabase: Cloud vs internal (self-hosted) ────────────────────
# Cloud uses the `supabase` plugin's own hosted MCP (mcp.supabase.com, OAuth) —
# nothing for us to wire. Internal can't use that (it's Cloud-only), so we
# register a direct Postgres MCP against the self-hosted DB. The chosen mode is
# saved to .local/.supabase-mode so './setup.sh update' re-applies the same fork
# non-interactively (the connection string is preserved from ~/.claude.json).
configure_supabase() {
  local mode="${1:-}"   # ""→prompt; else cloud|internal|skip

  if [ -z "$mode" ]; then
    header "Supabase"
    echo -e "  Which Supabase does this machine use?"
    echo -e "    ${BOLD}1${RESET}) Cloud     ${DIM}supabase.com — uses the plugin's hosted MCP (OAuth)${RESET}"
    echo -e "    ${BOLD}2${RESET}) Internal  ${DIM}self-hosted — direct Postgres MCP to your DB${RESET}"
    echo -e "    ${BOLD}3${RESET}) Skip"
    echo -n "  > "
    read -r sb_choice || sb_choice=""
    case "${sb_choice:-3}" in
      1) mode="cloud" ;;
      2) mode="internal" ;;
      *) mode="skip" ;;
    esac
  fi

  ensure_claude_json

  case "$mode" in
    cloud)
      remove_mcp_server supabase   # drop any stale internal Postgres MCP
      ok "Supabase: Cloud (plugin's hosted MCP — run its OAuth once inside Claude Code)"
      ;;
    internal)
      # Reuse a stored connection string if present, else prompt for it.
      local db_url
      db_url=$(jq -r '.mcpServers.supabase.env.POSTGRES_CONNECTION_STRING // empty' "$CLAUDE_JSON" 2>/dev/null || true)
      if [ -z "$db_url" ]; then
        echo -ne "  ${BOLD}Connection string${RESET} ${DIM}(postgresql://postgres:<pw>@your-db-host:5432/postgres)${RESET}: "
        read -r db_url || db_url=""
      fi
      if [ -z "$db_url" ]; then
        warn "No connection string — internal Supabase MCP not configured."
        warn "Set it later:  ./setup.sh supabase internal"
      else
        local json
        json=$(mcp_json_for supabase "$db_url" "")
        set_mcp_server supabase "$json" "false"
        ok "Supabase: internal (Postgres MCP → self-hosted DB)"
      fi
      ;;
    skip)
      skip "Supabase configuration skipped"
      ;;
    *)
      warn "Unknown Supabase mode: '$mode' (expected cloud|internal|skip)"
      return 0
      ;;
  esac

  mkdir -p "$DOTFILES_DIR/.local"
  echo "$mode" > "$DOTFILES_DIR/.local/.supabase-mode"
}

# ── Commands ──────────────────────────────────────────────────────

cmd_setup() {
  echo ""
  echo -e "${BOLD}${CYAN}  Claude Code Dotfiles Setup${RESET}"
  echo -e "${DIM}  ─────────────────────────────────${RESET}"
  echo ""

  local os
  os=$(detect_os)
  ok "Detected: $os ($(uname -s))"

  # Ensure prerequisites & assumed tooling are installed (OS-aware).
  ensure_dependencies

  mkdir -p "$DOTFILES_DIR/.local"

  # ── Profile selection ──
  local profile="${DOTFILES_PROFILE:-}"
  if [ -z "$profile" ] && [ -s "$DOTFILES_DIR/.local/.profile" ]; then
    profile=$(cat "$DOTFILES_DIR/.local/.profile")
  fi

  case "$profile" in
    desktop|vps)
      ok "Profile: $profile (saved)"
      ;;
    *)
      header "Machine type"
      echo -e "  ${BOLD}1${RESET}) Desktop (macOS / Linux GUI)"
      echo -e "  ${BOLD}2${RESET}) VPS / headless server"
      echo -n "  > "
      read -r profile_choice || profile_choice=""
      case "${profile_choice:-1}" in
        2) profile="vps" ;;
        *) profile="desktop" ;;
      esac
      ok "Profile: $profile"
      ;;
  esac
  printf '%s\n' "$profile" > "$DOTFILES_DIR/.local/.profile"

  # ── Personalization ──
  header "Personalization"

  local github_user="${DOTFILES_GITHUB_USER:-}" github_saved="false"
  if [ -n "$github_user" ]; then
    github_saved="true"
  elif [ -f "$DOTFILES_DIR/.local/.github-user" ]; then
    github_user=$(cat "$DOTFILES_DIR/.local/.github-user")
    github_saved="true"
  else
    echo -ne "  GitHub username (for commit policy, or Enter to skip): "
    read -r github_user || github_user=""
    printf '%s\n' "$github_user" > "$DOTFILES_DIR/.local/.github-user"
  fi

  local hide_ai="${DOTFILES_HIDE_AI:-}"
  if [ -n "$github_user" ]; then
    [ "$github_saved" = "true" ] && ok "GitHub: @$github_user (saved)" || ok "GitHub: @$github_user"
    [ -n "$hide_ai" ] || { [ ! -f "$DOTFILES_DIR/.local/.hide-ai" ] || hide_ai=$(cat "$DOTFILES_DIR/.local/.hide-ai"); }
    case "$hide_ai" in
      yes) ok "AI attribution hidden (saved)" ;;
      no) skip "Standard commit messages (saved)" ;;
      *)
        echo -ne "  Hide AI attribution in commits? (y/N): "
        read -r hide_ai_choice || hide_ai_choice=""
        case "${hide_ai_choice:-n}" in
          y|Y|yes) hide_ai="yes"; ok "AI attribution will be hidden" ;;
          *) hide_ai="no"; skip "Standard commit messages" ;;
        esac
        ;;
    esac
  else
    hide_ai="no"
    [ "$github_saved" = "true" ] && skip "GitHub username skipped (saved)" || skip "GitHub username skipped"
  fi
  printf '%s\n' "$hide_ai" > "$DOTFILES_DIR/.local/.hide-ai"

  # ── Remote Control vs telemetry opt-out (desktop profile only) ──
  local remote_control="${DOTFILES_REMOTE_CONTROL:-}"
  if [ "$profile" = "desktop" ]; then
    [ -n "$remote_control" ] || { [ ! -f "$DOTFILES_DIR/.local/.remote-control" ] || remote_control=$(cat "$DOTFILES_DIR/.local/.remote-control"); }
    case "$remote_control" in
      yes) ok "Remote Control enabled (saved)" ;;
      no) skip "Remote Control disabled (saved)" ;;
      *)
        header "Remote Control"
        echo -e "  The desktop profile disables Claude Code telemetry (DISABLE_TELEMETRY,"
        echo -e "  DO_NOT_TRACK, CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC). Claude Code also"
        echo -e "  gates feature-flag reads behind these vars, which silently disables"
        echo -e "  Remote Control (/rc) and other flag-gated features. ${DIM}Details in README.${RESET}"
        echo -ne "  Do you use Remote Control? Strips the opt-out vars (y/N): "
        read -r rc_choice || rc_choice=""
        case "${rc_choice:-n}" in
          y|Y|yes) remote_control="yes"; ok "Remote Control enabled (telemetry opt-out will be stripped)" ;;
          *) remote_control="no"; skip "Keeping telemetry opt-out (Remote Control stays unavailable)" ;;
        esac
        ;;
    esac
  else
    remote_control="no"
  fi
  printf '%s\n' "$remote_control" > "$DOTFILES_DIR/.local/.remote-control"

  # ── Link portable files ──
  header "Linking configuration files..."

  mkdir -p "$CLAUDE_DIR/scripts"
  mkdir -p "$CLAUDE_DIR/.backups"
  mkdir -p "$CLAUDE_DIR/.changelog"
  mkdir -p "$CLAUDE_DIR/references"

  # Copy reference files
  for ref in "$DOTFILES_DIR"/references/*.md; do
    [ -f "$ref" ] || continue
    cp "$ref" "$CLAUDE_DIR/references/$(basename "$ref")"
  done
  ok "Reference files copied to ~/.claude/references/"

  ensure_unlazy_payload
  # Install repo-owned skills
  install_skills

  # Mirror the agent-agnostic ones into Codex
  install_codex_skills

  # Install repo-owned slash commands
  install_commands

  # Assemble CLAUDE.md from layers
  assemble_claude_md "$profile" "$github_user" "$hide_ai"

  # Install profile-specific settings.json (symlink, or stripped copy for Remote Control)
  [ "$profile" = "desktop" ] && ensure_agenttrail
  install_settings "$profile" "$remote_control"

  # Every repo-owned link, from one definition (lib/links.sh).
  relink_all

  # herdr's per-harness hooks. After install_settings + relink_all on purpose:
  # the claude one registers itself in the settings.json just put in place.
  ensure_herdr_integrations

  # Not repo-owned links, so outside relink_all: pstack's shared-skills clone
  # and links, tmuxp session configs, and the zsh module registry + ~/.zshrc.
  sync_pstack
  link_tmux_sessions
  install_zsh_modules

  # ── Create .env if missing ──
  if [ ! -f "$CLAUDE_DIR/.env" ]; then
    cp "$DOTFILES_DIR/.env.example" "$CLAUDE_DIR/.env"
    chmod 600 "$CLAUDE_DIR/.env"
    ok "Created ~/.claude/.env (add API keys here)"
  else
    skip ".env already exists (kept as-is)"
  fi

  # ── Create .local/CLAUDE.md from template if missing ──
  mkdir -p "$DOTFILES_DIR/.local"
  if [ ! -f "$DOTFILES_DIR/.local/CLAUDE.md" ]; then
    cp "$DOTFILES_DIR/examples/local-CLAUDE.md" "$DOTFILES_DIR/.local/CLAUDE.md"
    ok ".local/CLAUDE.md created from template (customize it!)"
  else
    skip ".local/CLAUDE.md already exists"
  fi

  # ── Save profile choice for future updates ──
  echo "$profile" > "$DOTFILES_DIR/.local/.profile"
  echo "$github_user" > "$DOTFILES_DIR/.local/.github-user"
  echo "$hide_ai" > "$DOTFILES_DIR/.local/.hide-ai"
  echo "$remote_control" > "$DOTFILES_DIR/.local/.remote-control"

  # ── Projects workspace ──
  # A home for the user's code, so newcomers have somewhere to build.
  header "Projects workspace"
  local projects_dir="$HOME/Developer/Git"
  if [ -d "$projects_dir" ]; then
    skip "Projects directory exists: $projects_dir"
  else
    mkdir -p "$projects_dir"
    ok "Created projects directory: $projects_dir (your code lives here)"
  fi

  # ── MCP Integration selection ──
  local selection="" selection_saved="false"
  if [ -z "${DOTFILES_MCP:-}" ] && [ -f "$DOTFILES_DIR/.local/.mcp-selection" ]; then
    selection=$(cat "$DOTFILES_DIR/.local/.mcp-selection")
    selection_saved="true"
    ok "MCP selection: ${selection:-none} (saved)"
  else
  header "MCP Integrations"
  echo -e "  These extend Claude Code with external tools."
  echo -e "  ${DIM}Press Enter to skip all, or pick by number.${RESET}"
  echo ""

  local i=1
  for idx in $(visible_integration_indices "$profile"); do
    local entry="${INTEGRATIONS[$idx]}"
    local name desc needs_key
    name=$(get_field "$entry" 1)
    desc=$(get_field "$entry" 2)
    needs_key=$(get_field "$entry" 3)

    # The tag answers "will picking this prompt me?", so it reads ~/.claude/.env
    # the same way the install loop below does. A fixed "needs API key" told a
    # user whose keys were all in place that none of them were.
    local tag="" var missing_keys=""
    if [ "$needs_key" = "yes" ]; then
      for var in "$(get_field "$entry" 4)" "$(get_field "$entry" 6)"; do
        [ -n "$var" ] || continue
        [ -n "$(env_file_key "$var")" ] || missing_keys="${missing_keys:+$missing_keys, }$var"
      done
    fi
    if [ -n "$missing_keys" ]; then
      tag="${DIM}[needs ${missing_keys}]${RESET}"
    elif [ "$needs_key" = "yes" ]; then
      tag="${GREEN}[key in ~/.claude/.env]${RESET}"
    else
      tag="${GREEN}[ready]${RESET}"
    fi

    printf "  ${BOLD}%2d${RESET}) %-20s %s %b\n" "$i" "$name" "$desc" "$tag"
    i=$((i+1))
  done

  echo ""
  fi
  # An unattended run (ansible pipes a fixed set of answers into this script)
  # reaches this prompt with stdin already at EOF. `read` then yields "", and
  # "" means skip-all — which is how every fleet host ended up with
  # `mcpServers: null` while looking like a clean setup run. DOTFILES_MCP
  # answers the picker out of band so the unattended path states its intent.
  #
  # It takes NAMES, not menu numbers. Numbers shift whenever INTEGRATIONS gains
  # a row, and a playbook that quietly installs a different server after an
  # unrelated registry edit is the same class of silent-drift bug this fixes.
  if [ "$selection_saved" = "false" ]; then
    if [ -n "${DOTFILES_MCP:-}" ]; then
      selection="$DOTFILES_MCP"
      echo -e "  ${DIM}DOTFILES_MCP=${selection}${RESET}"
    else
      echo -e "  ${DIM}Examples: 1,2,3  |  1-5  |  all  |  none  |  Enter to skip${RESET}"
      echo -n "  > "
      read -r selection || selection=""
    fi
  fi

  # ── Parse selection ──
  # Captured, not piped: a process substitution would discard the exit status,
  # and an unknown name has to stop the run rather than silently install less.
  local selection_out
  if ! selection_out=$(integration_selection "$selection" "$profile"); then
    fail "MCP selection names an integration that is not in the registry — aborting"
    exit 1
  fi

  local selected=() sel_idx
  while IFS= read -r sel_idx; do
    [ -n "$sel_idx" ] && selected+=("$sel_idx")
  done <<< "$selection_out"

  local saved_selection="" saved_idx saved_name
  for saved_idx in "${selected[@]}"; do
    saved_name=$(get_field "${INTEGRATIONS[$saved_idx]}" 1)
    saved_selection="${saved_selection}${saved_selection:+,}${saved_name}"
  done
  [ -n "$saved_selection" ] || saved_selection="none"

  if [ -n "${DOTFILES_PREVIOUS_MCP_SELECTION:-}" ]; then
    local previous_mcp_names=() previous_mcp_name
    IFS=',' read -ra previous_mcp_names <<< "$DOTFILES_PREVIOUS_MCP_SELECTION"
    for previous_mcp_name in "${previous_mcp_names[@]}"; do
      [ "$previous_mcp_name" = "none" ] && continue
      case ",$saved_selection," in
        *",$previous_mcp_name,"*) ;;
        *)
          remove_mcp_server "$previous_mcp_name"
          ok "${previous_mcp_name} deselected and removed from MCP config"
          ;;
      esac
    done
  fi
  printf '%s\n' "$saved_selection" > "$DOTFILES_DIR/.local/.mcp-selection"

  if [ ${#selected[@]} -eq 0 ]; then
    skip "Skipped integrations (run './setup.sh add <name>' later)"
  fi

  # ── Configure selected integrations ──
  if [ ${#selected[@]} -gt 0 ]; then
    ensure_claude_json
    echo ""
    local enabled_count=0

    # integration_selection prints INTEGRATIONS indices directly, so there is
    # no longer a menu-position indirection to resolve here.
    for real_idx in "${selected[@]}"; do
      local entry="${INTEGRATIONS[$real_idx]}"
      local name desc needs_key key_var extra_vars
      name=$(get_field "$entry" 1)
      desc=$(get_field "$entry" 2)
      needs_key=$(get_field "$entry" 3)
      key_var=$(get_field "$entry" 4)
      extra_vars=$(get_field "$entry" 6)

      local key_val="" extra_val=""

      if [ "$selection_saved" = "true" ]; then
        local saved_mcp_key
        saved_mcp_key=$(mcp_key_for "$name")
        if jq -e --arg k "$saved_mcp_key" '(.mcpServers // {}) | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1; then
          skip "${name} already configured (saved)"
          continue
        fi
      fi

      if [ "$needs_key" = "yes" ]; then
        key_val=$(env_file_key "$key_var")
        if [ -n "$key_val" ]; then
          ok "${key_var} taken from ~/.claude/.env"
        elif [ "$selection_saved" = "false" ]; then
          echo -ne "  ${BOLD}${name}${RESET} - ${key_var} (Enter to skip): "
          read -r key_val || key_val=""
        fi

        # Without its key the server cannot start, and an entry in
        # ~/.claude.json always starts, so it is not added at all.
        if [ -z "$key_val" ]; then
          skip "${name} not added (no ${key_var} yet) — ./setup.sh add ${name} once you have it"
          continue
        fi

        # Check for extra vars (URL etc)
        if [ -n "$extra_vars" ]; then
          extra_val=$(env_file_key "$extra_vars")
          if [ -z "$extra_val" ] && [ "$selection_saved" = "false" ]; then
            echo -ne "  ${BOLD}${name}${RESET} - ${extra_vars}: "
            read -r extra_val || extra_val=""
          fi

          if [ -z "$extra_val" ]; then
            skip "${name} not added (no ${extra_vars} yet) — ./setup.sh add ${name} once you have it"
            continue
          fi
        fi
      fi

      local json
      json=$(mcp_json_for "$name" "$key_val" "$extra_val")
      set_mcp_server "$name" "$json"
      forget_quarantine "$(mcp_key_for "$name")"
      ok "${name} enabled"
      enabled_count=$((enabled_count+1))
    done

    echo ""
    ok "${enabled_count} integration(s) active."
  fi

  # Entries an older setup marked "disabled" were running all along; take
  # them out. Existing selected servers may still contain PLACEHOLDER from an
  # earlier run. Keep ~/.claude/.env as the source of truth without exposing keys.
  drop_disabled_mcp_servers
  sync_mcp_keys

  # ── Supabase: Cloud vs internal ──
  local supabase_mode="${DOTFILES_SUPABASE_MODE:-}"
  [ -n "$supabase_mode" ] || { [ ! -f "$DOTFILES_DIR/.local/.supabase-mode" ] || supabase_mode=$(cat "$DOTFILES_DIR/.local/.supabase-mode"); }
  configure_supabase "$supabase_mode"

  # ── Plugin stack ──
  header "Agentic plugin stack"
  echo -e "  Installs the plugins that power the workflow (superpowers, ui-ux-pro-max,"
  echo -e "  feature-dev, code-review, claude-mem, agent-browser, codex, and more)."
  echo -e "  ${DIM}Core auto-installs; optional plugins are opt-in. Reversible anytime.${RESET}"
  local plugins_choice="${DOTFILES_PLUGIN_STACK:-}"
  [ -n "$plugins_choice" ] || { [ ! -f "$DOTFILES_DIR/.local/.plugin-stack" ] || plugins_choice=$(cat "$DOTFILES_DIR/.local/.plugin-stack"); }
  if [ -z "$plugins_choice" ]; then
    echo -ne "  Install the plugin stack now? (Y/n): "
    read -r plugins_choice || plugins_choice=""
    plugins_choice="${plugins_choice:-y}"
    printf '%s\n' "$plugins_choice" > "$DOTFILES_DIR/.local/.plugin-stack"
  else
    skip "Plugin stack choice: $plugins_choice (saved)"
  fi
  case "${plugins_choice:-y}" in
    n|N|no) skip "Skipped (run ./scripts/bootstrap-plugins.sh later)" ;;
    *) "$DOTFILES_DIR/scripts/bootstrap-plugins.sh" || warn "Plugin bootstrap had issues — re-run ./scripts/bootstrap-plugins.sh" ;;
  esac

  # ── Summary ──
  header "Setup complete!"
  echo ""
  echo -e "  Profile:  ${CYAN}${profile}${RESET}"
  echo -e "  Config:   ${CYAN}${DOTFILES_DIR}${RESET}"
  echo -e "  ${DIM}Edit the source files in the repo, changes reflect immediately.${RESET}"
  echo -e "  ${DIM}Note: CLAUDE.md is assembled (not symlinked). Run './setup.sh update' after edits.${RESET}"
  echo ""
  echo -e "  ${BOLD}${CYAN}New here? Open Claude Code and say: ${RESET}${BOLD}help me get started${RESET}"
  echo -e "  ${DIM}Or read GETTING-STARTED.md for the full walkthrough.${RESET}"
  echo ""
  echo -e "  ${BOLD}Next steps:${RESET}"
  echo -e "    ${DIM}Add API keys:${RESET}    ./setup.sh add firecrawl"
  echo -e "    ${DIM}List status:${RESET}     ./setup.sh list"
  echo -e "    ${DIM}Edit env vars:${RESET}   vim ~/.claude/.env"
  echo -e "    ${DIM}Local config:${RESET}    vim .local/CLAUDE.md"
  echo -e "    ${DIM}Rebuild config:${RESET}  ./setup.sh update"
  echo ""
}

cmd_add() {
  local name="${1:-}"
  if [ -z "$name" ]; then
    echo "Usage: ./setup.sh add <integration-name>"
    echo "Run './setup.sh list' to see available integrations."
    exit 1
  fi

  # Find the integration
  local found=""
  for entry in "${INTEGRATIONS[@]}"; do
    local entry_name
    entry_name=$(get_field "$entry" 1)
    if [ "$entry_name" = "$name" ]; then
      found="$entry"
      break
    fi
  done

  if [ -z "$found" ]; then
    fail "Unknown integration: $name"
    echo "  Run './setup.sh list' to see available integrations."
    exit 1
  fi

  local desc needs_key key_var extra_vars
  desc=$(get_field "$found" 2)
  needs_key=$(get_field "$found" 3)
  key_var=$(get_field "$found" 4)
  extra_vars=$(get_field "$found" 6)

  ensure_claude_json

  local key_val="" extra_val=""

  # ~/.claude/.env is the one store for secrets; ~/.claude.json only carries a
  # copy that sync_mcp_keys re-derives from it. A typed key is therefore saved
  # to the env file first, or it would vanish on the next `update`. A key the
  # env file already has is offered for replacement only at a terminal, so a
  # scripted run keeps using it without a prompt.
  if [ "$needs_key" = "yes" ]; then
    echo -ne "${BOLD}${name}${RESET} - ${desc}\n"
    key_val=$(env_file_key "$key_var")
    if [ -n "$key_val" ] && [ ! -t 0 ]; then
      ok "${key_var} taken from ~/.claude/.env"
    else
      local typed=""
      if [ -n "$key_val" ]; then
        echo -ne "  ${key_var} (Enter to keep the one in ~/.claude/.env): "
      else
        echo -ne "  ${key_var} (required): "
      fi
      read -r typed || typed=""
      if [ -n "$typed" ]; then
        key_val="$typed"
        env_set "$key_var" "$key_val"
        ok "Saved ${key_var} to ~/.claude/.env"
      elif [ -n "$key_val" ]; then
        ok "${key_var} kept from ~/.claude/.env"
      fi
    fi

    if [ -z "$key_val" ]; then
      fail "API key required for $name"
      exit 1
    fi

    if [ -n "$extra_vars" ]; then
      extra_val=$(env_file_key "$extra_vars")
      if [ -n "$extra_val" ] && [ ! -t 0 ]; then
        ok "${extra_vars} taken from ~/.claude/.env"
      else
        local typed_extra=""
        if [ -n "$extra_val" ]; then
          echo -ne "  ${extra_vars} (Enter to keep the one in ~/.claude/.env): "
        else
          echo -ne "  ${extra_vars}: "
        fi
        read -r typed_extra || typed_extra=""
        if [ -n "$typed_extra" ]; then
          extra_val="$typed_extra"
          env_set "$extra_vars" "$extra_val"
          ok "Saved ${extra_vars} to ~/.claude/.env"
        fi
      fi

      if [ -z "$extra_val" ]; then
        fail "${extra_vars} required for $name"
        exit 1
      fi
    fi
  fi

  local json
  json=$(mcp_json_for "$name" "$key_val" "$extra_val")
  set_mcp_server "$name" "$json"
  forget_quarantine "$(mcp_key_for "$name")"
  ok "${name} enabled!"
}

cmd_list() {
  header "MCP Integrations"

  # Read saved profile
  local profile="desktop"
  if [ -f "$DOTFILES_DIR/.local/.profile" ]; then
    profile=$(cat "$DOTFILES_DIR/.local/.profile")
  fi

  local i=1
  for entry in "${INTEGRATIONS[@]}"; do
    local name desc needs_key desktop_only
    name=$(get_field "$entry" 1)
    desc=$(get_field "$entry" 2)
    needs_key=$(get_field "$entry" 3)
    desktop_only=$(get_field "$entry" 7)

    # Mark desktop-only on VPS
    local profile_tag=""
    if [ "$profile" = "vps" ] && [ "$desktop_only" = "yes" ]; then
      profile_tag=" ${DIM}(desktop only)${RESET}"
    fi

    local mcp_key status_icon
    mcp_key=$(mcp_key_for "$name")

    if jq -e --arg k "$mcp_key" '.mcpServers // {} | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1; then
      status_icon="${GREEN}●${RESET} active  "
    elif jq -e --arg k "$mcp_key" '.servers // {} | has($k)' \
           "$(mcp_quarantine_path "$CLAUDE_JSON")" >/dev/null 2>&1; then
      status_icon="${YELLOW}○${RESET} quarantined"
    else
      status_icon="${DIM}·${RESET} not added"
    fi

    printf "  %2d) %-20s %s  %b%b\n" "$i" "$name" "$desc" "$status_icon" "$profile_tag"
    i=$((i+1))
  done

  echo ""
  echo -e "  ${DIM}Profile: ${profile}${RESET}"
  echo -e "  ${DIM}Enable:  ./setup.sh add <name>${RESET}"
  echo -e "  ${DIM}Config:  ~/.claude.json${RESET}"
}

cmd_update() {
  # --no-pull: re-apply config from the tree AS-IS. Used by the push-mode
  # deploy (ansible-ai/push-config.yml), which rsyncs the control node's
  # working tree here first — a git pull would immediately clobber it.
  local no_pull="no"
  [ "${1:-}" = "--no-pull" ] && no_pull="yes"
  header "Updating..."
  cd "$DOTFILES_DIR"
  # Fingerprint this script BEFORE the pull so we can tell if the pull rewrites
  # it (see the re-exec guard below). `if` (not `&& `) to stay set -e-safe.
  local self="$DOTFILES_DIR/setup.sh" before_hash=""
  if [ -f "$self" ]; then before_hash="$(cksum "$self" 2>/dev/null || true)"; fi

  # Sync with the remote. Fleet checkouts (vps profile) are deploy mirrors —
  # plugin installs write enabledPlugins through the settings.json symlink and
  # dirty the tree on every host, and `pull --rebase --autostash` against that
  # dirt eventually re-applies the stash with CONFLICT MARKERS in the live
  # settings file while git still exits 0. So vps hard-resets to upstream
  # (install_settings + the profile re-apply below regenerate everything).
  # Desktop checkouts are real working copies and keep rebase+autostash — but
  # failures are loud now: a host with stale config must never report OK.
  # "PULL-FAILED" is a sentinel ansible-ai/update.yml can grep for.
  local saved_profile="desktop" head_before="" pull_status="up-to-date"
  [ -f "$DOTFILES_DIR/.local/.profile" ] && saved_profile="$(cat "$DOTFILES_DIR/.local/.profile")"
  if [ "$no_pull" = "yes" ]; then
    skip "Git sync skipped (--no-pull — applying the tree as pushed)"
  elif ! git rev-parse --git-dir >/dev/null 2>&1; then
    skip "Not a git repo — skipping pull"
  else
    head_before="$(git rev-parse HEAD 2>/dev/null || true)"
    if [ "$saved_profile" = "vps" ]; then
      if git fetch origin && git reset --hard '@{u}'; then
        ok "Synced to upstream (deploy mirror — host-local edits discarded)"
      else
        fail "PULL-FAILED: git fetch/reset failed — config would go stale, aborting"
        exit 1
      fi
    else
      if git pull --rebase --autostash; then
        ok "Pulled latest changes (local edits preserved)"
      else
        fail "PULL-FAILED: git pull failed (see git's error above; check: git status)"
        exit 1
      fi
    fi
    # An autostash re-apply can conflict while the pull itself exits 0 — and
    # these files are what the live ~/.claude config symlinks point at.
    if [ -n "$(git ls-files -u)" ]; then
      fail "PULL-FAILED: unmerged files in the tree (fix: git status, then git stash drop or resolve)"
      exit 1
    fi
    [ "$head_before" != "$(git rev-parse HEAD 2>/dev/null || true)" ] && pull_status="updated"
    echo -e "  ${DIM}pull-status: ${pull_status}${RESET}"
  fi

  # Re-exec when the pull rewrote setup.sh itself. bash parsed the OLD file into
  # memory before the pull, so a change to cmd_update (or any helper it calls)
  # wouldn't take effect until the NEXT run — the "two-run lag" that bit the
  # fleet the first time the plugin refresh shipped. Re-running the new version
  # here makes every update single-pass. SETUP_REEXECED guards it to run once.
  if [ -z "${SETUP_REEXECED:-}" ] && [ -n "$before_hash" ] \
     && [ "$before_hash" != "$(cksum "$self" 2>/dev/null || true)" ]; then
    ok "setup.sh changed in the pull — re-running with the updated version"
    exec env SETUP_REEXECED=1 bash "$self" update
  fi

  # update skips the full dependency pass, and detect_pkg_manager lives inside
  # ensure_dependencies — so every install below this line used to run against
  # an empty PKG_MANAGER, which is neither "apt" nor "unknown" and so matched
  # pkg_install's silent `*) return 1`. That killed `setup.sh update` on six
  # Linux hosts at ensure_zsh with no apt output at all. Must run BEFORE any
  # ensure_* call. Cheap and side-effect-free: two `command -v` probes.
  detect_pkg_manager

  # uv joined ensure_dependencies after the early hosts were set up, and
  # update (unlike setup) skips the full dependency pass — so converge it
  # here. headroom's install/upgrade (agents-update.sh) rides on `uv tool`
  # wherever pipx is absent, which is most of the fleet. Idempotent: no-ops
  # when uv is already present.
  ensure_uv

  # Same reasoning as ensure_uv above: this lives in the dependency pass that
  # update skips, and the hosts that need it most are the provisioned ones that
  # never run `setup.sh` again. It repairs a seeded serena_config.yml missing
  # the required `projects` key, which otherwise makes serena abort on every
  # launch. Idempotent: a complete config is left untouched.
  ensure_serena_dashboard_off

  # Read saved preferences
  local profile="desktop" github_user="" hide_ai="no" remote_control="no"
  if [ -f "$DOTFILES_DIR/.local/.profile" ]; then
    profile=$(cat "$DOTFILES_DIR/.local/.profile")
  else
    # A missing .local/ means NO answers were saved — updating with defaults
    # silently applies the desktop profile, which put two fleet servers on
    # the wrong profile once. Warn loudly; don't guess quietly.
    warn "No saved profile (.local/.profile) — defaulting to 'desktop'"
    warn "Fleet host? Fix with:  mkdir -p .local && echo vps > .local/.profile"
  fi
  if [ -f "$DOTFILES_DIR/.local/.github-user" ]; then
    github_user=$(cat "$DOTFILES_DIR/.local/.github-user")
  fi
  if [ -f "$DOTFILES_DIR/.local/.hide-ai" ]; then
    hide_ai=$(cat "$DOTFILES_DIR/.local/.hide-ai")
  fi
  if [ -f "$DOTFILES_DIR/.local/.remote-control" ]; then
    remote_control=$(cat "$DOTFILES_DIR/.local/.remote-control")
  fi

  # Update reference files
  mkdir -p "$CLAUDE_DIR/references"
  for ref in "$DOTFILES_DIR"/references/*.md; do
    [ -f "$ref" ] || continue
    cp "$ref" "$CLAUDE_DIR/references/$(basename "$ref")"
  done
  ok "Reference files updated"

  ensure_unlazy_payload
  refresh_vendored_skills "$no_pull"
  # Re-install repo-owned skills
  install_skills

  # Re-mirror the agent-agnostic ones into Codex
  install_codex_skills

  # skillspector's skill is fetched from upstream, not vendored, so install_skills
  # above never sees it — and ensure_dependencies (which would) doesn't run on an
  # update. Without this the fleet gets the scanner binary from agents-update.sh
  # but no guide telling agents to run it, which is how it shipped the first time.
  # Deliberately NOT guarded on the CLI being present. update.yml runs this
  # step BEFORE agents-update.sh, which is what installs skillspector — so on a
  # host's first pass the guard saw no binary, skipped, and the CLI landed
  # seconds later, leaving the fleet with a scanner and no skill until someone
  # updated twice. Fetching unconditionally converges in a single pass; the
  # worst case is a 7KB guide on a host whose install failed.
  fetch_skillspector_skill

  # Re-install repo-owned slash commands
  install_commands

  # Refresh the plugin stack: pull latest marketplace catalogs (so installed
  # plugins update on next start) and install any newly-listed CORE plugins.
  # --core-only keeps it non-interactive — essential for the unattended fleet
  # update (ansible-ai/update.yml → `setup.sh update`). The script resolves
  # `claude` on PATH itself, so this works in a bare shell.
  if [ -x "$DOTFILES_DIR/scripts/bootstrap-plugins.sh" ]; then
    "$DOTFILES_DIR/scripts/bootstrap-plugins.sh" --core-only \
      || warn "Plugin refresh had issues — re-run ./scripts/bootstrap-plugins.sh"
  fi

  # Reassemble CLAUDE.md
  assemble_claude_md "$profile" "$github_user" "$hide_ai"

  # Re-install settings (honors saved Remote Control choice) and re-link everything
  [ "$profile" = "desktop" ] && ensure_agenttrail
  install_settings "$profile" "$remote_control"

  # Every repo-owned link, from one definition (lib/links.sh).
  relink_all

  # herdr's per-harness hooks. After install_settings + relink_all on purpose:
  # the claude one registers itself in the settings.json just put in place.
  ensure_herdr_integrations

  # Not repo-owned links, so outside relink_all: pstack's shared-skills clone
  # and links, tmuxp session configs, and the zsh module registry + ~/.zshrc.
  sync_pstack
  link_tmux_sessions
  install_zsh_modules

  # Re-apply the saved Supabase fork (cloud/internal). Preserves the stored
  # connection string, so this stays non-interactive on update.
  if [ -f "$DOTFILES_DIR/.local/.supabase-mode" ]; then
    configure_supabase "$(cat "$DOTFILES_DIR/.local/.supabase-mode")"
  fi

  # Entries an older setup marked "disabled" were running all along; take them
  # out before the key sync, which only serves servers that are on.
  drop_disabled_mcp_servers

  # Pull every MCP secret back from ~/.claude/.env, the one place they are
  # maintained. Runs last so it also repairs blocks the steps above rewrote.
  sync_mcp_keys

  ok "Update complete (profile: $profile)"
}

cmd_env() {
  local key="${1:-}" val="${2:-}"
  if [ -z "$key" ]; then
    echo "Usage: ./setup.sh env KEY_NAME [value]"
    echo "  If no value given, prompts for it."
    exit 1
  fi

  if [ -z "$val" ]; then
    echo -ne "  ${BOLD}${key}${RESET}: "
    read -r val || val=""
  fi

  if [ -z "$val" ]; then
    fail "No value provided"
    exit 1
  fi

  env_set "$key" "$val"
  ok "Saved ${key} to ~/.claude/.env"
}

# Write KEY=VAL into ~/.claude/.env (0600), replacing any earlier line for KEY.
# The value only ever passes through printf, a builtin, so it never lands on a
# command line where `ps` could show it — and a `|` in a token can't break a
# sed expression the way the old in-place edit could.
env_set() {
  local key="$1" val="$2" env_file="$CLAUDE_DIR/.env" tmp
  touch "$env_file"
  chmod 600 "$env_file"
  tmp=$(mktemp "${env_file}.XXXXXX")
  grep -vE "^[[:space:]]*(export[[:space:]]+)?${key}=" "$env_file" > "$tmp" || true
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$env_file"
}

# Open a URL in the desktop browser when there is one; headless hosts just
# get the URL printed by the caller.
open_url() {
  if [ "$(uname)" = "Darwin" ]; then
    open "$1" 2>/dev/null || true
  elif [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && command -v xdg-open &>/dev/null; then
    xdg-open "$1" >/dev/null 2>&1 || true
  fi
}

# Find every configured MCP server that needs a key it doesn't have, open the
# page that issues one, and save what is pasted. ~/.claude/.env stays the one
# store; sync_mcp_keys then derives ~/.claude.json from it. A server not in
# ~/.claude.json is off, and no key is demanded for it.
#
# Plugin and hosted-HTTP servers authenticate by OAuth inside Claude Code, and
# no script can drive that flow, so they are only listed with the /mcp step.
cmd_tokens() {
  [ -f "$CLAUDE_JSON" ] || { fail "No ~/.claude.json — run ./setup.sh first"; exit 1; }
  header "MCP API keys"

  local entry name key_var key_url mcp_key val baked unset_keys=0
  for entry in "${INTEGRATIONS[@]}"; do
    [ "$(get_field "$entry" 3)" = "yes" ] || continue
    name=$(get_field "$entry" 1)
    key_var=$(get_field "$entry" 4)
    key_url=$(get_field "$entry" 8)
    mcp_key=$(mcp_key_for "$name")

    jq -e --arg k "$mcp_key" '(.mcpServers // {}) | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1 || continue

    val=$(env_file_key "$key_var")
    baked=$(jq -r --arg k "$mcp_key" --arg v "$key_var" '.mcpServers[$k].env[$v] // empty' "$CLAUDE_JSON")
    if [ -n "$val" ] && [ "$val" != "PLACEHOLDER" ]; then
      ok "${name}: ${key_var} set"
      continue
    elif [ -n "$baked" ] && [ "$baked" != "PLACEHOLDER" ]; then
      ok "${name}: ${key_var} set (in ~/.claude.json only)"
      continue
    fi

    unset_keys=$((unset_keys + 1))
    warn "${name}: ${key_var} missing"
    echo -e "    Get one at: ${key_url:-the ${name} instance settings page}"
    if [ ! -t 0 ]; then continue; fi
    [ -z "$key_url" ] || open_url "$key_url"
    echo -n "    Paste ${key_var} (Enter to skip): "
    read -rs val || val=""
    echo
    if [ -z "$val" ]; then
      skip "${name}: skipped"
      continue
    fi
    env_set "$key_var" "$val"
    ok "${name}: saved ${key_var} to ~/.claude/.env"
    unset_keys=$((unset_keys - 1))
  done
  [ "$unset_keys" -eq 0 ] || echo -e "  ${DIM}${unset_keys} key(s) still missing — re-run ./setup.sh tokens in a terminal${RESET}"

  sync_mcp_keys

  header "Plugin / hosted MCP sign-ins"
  if ! command -v claude &>/dev/null; then
    skip "claude not on PATH — cannot check plugin sign-ins"
    return 0
  fi
  local needs
  needs=$(claude mcp list 2>/dev/null | grep "Needs authentication" | sed -E 's/: .*//' || true)
  if [ -z "$needs" ]; then
    ok "No server is waiting on a sign-in"
    return 0
  fi
  while IFS= read -r name; do
    warn "${name}: needs sign-in"
  done <<< "$needs"
  echo -e "  ${DIM}OAuth runs inside Claude Code: start \`claude\`, type /mcp, pick each one, choose Authenticate.${RESET}"
}

# ── cache-guard policy (.local/.cache-policy, gitignored) ─────────
# Declares this machine's prompt-cache TTL for hooks/cache-guard.sh. A setup
# choice, never detection: auth is not inferred from env vars or secrets.
# Non-destructive — rewrites only the keys it owns and preserves the rest
# (mode/profile survive each other's updates). Never sets
# ENABLE_PROMPT_CACHING_1H: that raises write costs and stays a user call.
cmd_cache() {
  local arg="${1:-}" ttl="${2:-}" pf="$DOTFILES_DIR/.local/.cache-policy"
  local cur_profile="" cur_mode="" cur_ttl="" cur_margin=""
  if [ -f "$pf" ]; then
    cur_profile=$(sed -n 's/^profile=//p' "$pf" | head -n1)
    cur_mode=$(sed -n 's/^mode=//p' "$pf" | head -n1)
    cur_ttl=$(sed -n 's/^ttl_seconds=//p' "$pf" | head -n1)
    cur_margin=$(sed -n 's/^warning_margin_seconds=//p' "$pf" | head -n1)
  fi

  case "$arg" in
    subscription) cur_profile=subscription; cur_ttl=3600; cur_margin=600 ;;
    api)          cur_profile=api;          cur_ttl=300;  cur_margin=60 ;;
    custom)
      case "$ttl" in '' | *[!0-9]*)
        fail "Usage: ./setup.sh cache custom <ttl_seconds>"; exit 1 ;;
      esac
      cur_profile=custom; cur_ttl="$ttl"
      cur_margin=$((ttl / 6)); [ "$cur_margin" -gt 600 ] && cur_margin=600
      [ "$cur_margin" -lt 30 ] && cur_margin=30
      ;;
    off)          cur_profile=off ;;
    warn | protect | observe) cur_mode="$arg" ;;
    '')
      header "cache-guard policy"
      if [ -f "$pf" ]; then
        sed 's/^/    /' "$pf"
      else
        skip "No policy yet — defaults apply (subscription: 1h TTL, warn mode)"
      fi
      echo ""
      echo "  Usage: ./setup.sh cache subscription|api|off      TTL profile"
      echo "         ./setup.sh cache custom <ttl_seconds>      explicit TTL"
      echo "         ./setup.sh cache observe|warn|protect      prompt-time mode"
      return 0
      ;;
    *) fail "Unknown cache option: $arg (subscription|api|custom <s>|off|observe|warn|protect)"; exit 1 ;;
  esac

  mkdir -p "$DOTFILES_DIR/.local"
  {
    echo "profile=${cur_profile:-subscription}"
    echo "mode=${cur_mode:-warn}"
    [ -n "$cur_ttl" ] && echo "ttl_seconds=$cur_ttl"
    [ -n "$cur_margin" ] && echo "warning_margin_seconds=$cur_margin"
    # Carry through any hand-tuned keys this command does not manage.
    # (|| true: grep exits 1 on no match, which would trip set -e.)
    { [ -f "$pf" ] && grep -E '^(protect_threshold_tokens|warn_threshold_tokens|notify)=' "$pf"; } || true
  } > "$pf.new"
  mv "$pf.new" "$pf"
  ok "cache-guard policy written to .local/.cache-policy"
  sed 's/^/    /' "$pf"
}

cmd_clean_setup() {
  local answer_file
  export DOTFILES_PREVIOUS_MCP_SELECTION=""
  export DOTFILES_PREVIOUS_PLUGIN_SELECTION=""
  [ ! -f "$DOTFILES_DIR/.local/.mcp-selection" ] || \
    DOTFILES_PREVIOUS_MCP_SELECTION=$(cat "$DOTFILES_DIR/.local/.mcp-selection")
  [ ! -f "$DOTFILES_DIR/.local/.plugin-selection" ] || \
    DOTFILES_PREVIOUS_PLUGIN_SELECTION=$(cat "$DOTFILES_DIR/.local/.plugin-selection")
  for answer_file in \
    "$DOTFILES_DIR/.local/.profile" \
    "$DOTFILES_DIR/.local/.github-user" \
    "$DOTFILES_DIR/.local/.hide-ai" \
    "$DOTFILES_DIR/.local/.remote-control" \
    "$DOTFILES_DIR/.local/.mcp-selection" \
    "$DOTFILES_DIR/.local/.supabase-mode" \
    "$DOTFILES_DIR/.local/.plugin-stack" \
    "$DOTFILES_DIR/.local/.plugin-selection"; do
    [ ! -e "$answer_file" ] || rm -f "$answer_file"
  done
  ok "Cleared remembered setup answers (secrets and configured integrations kept)"
  cmd_setup
}

# ── Main ──────────────────────────────────────────────────────────
case "${1:-}" in
    provision-herdr-temporal) shift; exec bash "$DOTFILES_DIR/scripts/provision-herdr-temporal.sh" "$@" ;;
    check-herdr-temporal) shift; exec python3 "$DOTFILES_DIR/scripts/herdr-temporal-check.py" "$@" ;;
  add)      cmd_add "${2:-}" ;;
  list)     cmd_list ;;
  update|--update) cmd_update "${2:-}" ;;
  env)      cmd_env "${2:-}" "${3:-}" ;;
  tokens)   cmd_tokens ;;
  cache)    cmd_cache "${2:-}" "${3:-}" ;;
  supabase) configure_supabase "${2:-}" ;;
  # Install/upgrade only the zsh module registry. Re-running is the upgrade
  # path, so repeating this is safe and it never touches the agent CLIs.
  zsh)      detect_os >/dev/null; detect_pkg_manager; install_zsh_modules ;;
  # Hold a sibling agent CLI at its installed version. Pins are plain state,
  # not a prompt, so one set here also holds on unattended upgrade runs
  # (ansible-ai/update.yml, cron) — configure them before those run.
  pin)      exec bash "$DOTFILES_DIR/scripts/pin.sh" "${2:-}" "${3:-}" ;;
  --clean)  cmd_clean_setup ;;
  help|--help|-h)
    echo "Claude Code Dotfiles Setup"
    echo ""
    echo "Usage:"
    echo "  ./setup.sh              Initial setup (profile + integrations)"
    echo "  ./setup.sh --clean      Forget saved answers and ask setup questions again"
    echo "  ./setup.sh add <name>   Add/enable a single MCP integration"
    echo "  ./setup.sh list         Show all integrations and their status"
    echo "  ./setup.sh provision-herdr-temporal --artifact FILE --sha256 HASH"
    echo "                          Install a pinned worker release; never starts agents"
    echo "  ./setup.sh check-herdr-temporal [--offline]  Read-only readiness report"
    echo "  ./setup.sh zsh          Install or upgrade only the zsh module registry"
    echo "  ./setup.sh env KEY [v]  Add an API key to ~/.claude/.env"
    echo "  ./setup.sh tokens       Find MCP keys/sign-ins still missing; open the page to get each"
    echo "  ./setup.sh cache [p]    cache-guard policy (subscription|api|custom <s>|off,"
    echo "                          or mode: observe|warn|protect; no arg shows current)"
    echo "  ./setup.sh supabase [m] Configure Supabase MCP (m = cloud|internal, or prompt)"
    echo "  ./setup.sh pin [c]      Hold an agent CLI at its version, incl. on unattended"
    echo "                          runs (list|add <name>|remove <name>)"
    echo "  ./setup.sh update       Pull latest and reassemble config"
    echo "                          (alias: ./setup.sh --update)"
    echo "                          (--no-pull: reassemble without touching git)"
    echo "  ./setup.sh help         Show this help"
    ;;
  "")     cmd_setup ;;
  *)
    # A misspelt subcommand (`./setup.sh aad firecrawl`) used to land here and
    # silently run the whole setup. Only a bare `./setup.sh` means setup.
    fail "Unknown command: $1"
    echo "  Run './setup.sh help' for the list of commands."
    exit 1
    ;;
esac
