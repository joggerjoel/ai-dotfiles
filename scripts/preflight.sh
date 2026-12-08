#!/bin/bash
# preflight.sh — verify that configured assets actually work.
#
# Deliberately NOT `set -e`: probes are expected to fail, and the script must
# continue and report rather than abort on the first broken asset.
set -uo pipefail

# -P: physical/resolved. _probe_one_link resolves relative link targets the
# same way (pwd -P); a plain `pwd` here would preserve a symlinked ancestor
# (symlinked $HOME, symlinked /Users, a bind mount) in DOTFILES_DIR while a
# repo-owned link's target is always an absolute, resolved path — the two
# would then never prefix-match and every healthy link would misreport as
# "stale but resolving".
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=lib/integrations.sh
source "$DOTFILES_DIR/lib/integrations.sh"

# Every path is overridable so tests never read the real $HOME.
CLAUDE_JSON="${PREFLIGHT_CLAUDE_JSON:-$HOME/.claude.json}"
QUARANTINE_JSON="$(mcp_quarantine_path "$CLAUDE_JSON")"
SETTINGS_JSON="${PREFLIGHT_SETTINGS_JSON:-$HOME/.claude/settings.json}"
ENV_FILE="${PREFLIGHT_ENV_FILE:-$HOME/.claude/.env}"
SKILLS_DIR="${PREFLIGHT_SKILLS_DIR:-$DOTFILES_DIR/skills}"
# Plugin health specs, newline-separated, same fields as PLUGIN_ASSETS.
# Overridable for the same reason every path above is: a plugin's CLI resolves
# on PATH and its ledger is an absolute path in the real $HOME, neither of
# which can be redirected the way SKILLS_DIR can. Without this seam every
# fixture run would probe this machine's actual plugins and a healthy fixture
# would fail because something unrelated was broken. `-` not `:-`, so a
# fixture can set it EMPTY to mean "no plugins" rather than "use the default".
PLUGIN_SPECS="${PREFLIGHT_PLUGIN_ASSETS-$(printf '%s\n' ${PLUGIN_ASSETS+"${PLUGIN_ASSETS[@]}"})}"
SMOKE_DIR="${PREFLIGHT_SMOKE_DIR:-$DOTFILES_DIR/tests/smoke}"
MCP_TIMEOUT="${PREFLIGHT_MCP_TIMEOUT:-180}"

# Managed link locations. Overridable so tests never read the real $HOME.
PREFLIGHT_LINK_DIRS="${PREFLIGHT_LINK_DIRS-$HOME/.claude/scripts:$HOME/.claude/hooks:$HOME/.local/bin:$HOME/.codex/prompts}"
# Non-symlinks are skipped by probe_links (it only probes paths that are
# `-L`), so a stripped-copy settings.json (the Remote Control case — see
# install_settings in setup.sh) is harmless here.
PREFLIGHT_LINK_FILES="${PREFLIGHT_LINK_FILES-$HOME/.claude/statusline.sh:$HOME/.claude/settings.json:$HOME/AGENTS.md:$HOME/.codex/AGENTS.md:$HOME/.config/opencode/AGENTS.md}"
PREFLIGHT_DOTFILES_DIR="${PREFLIGHT_DOTFILES_DIR:-$DOTFILES_DIR}"
# Written by setup.sh. The vps profile has no browser, so its CLAUDE.md forbids
# agent-browser rather than mandating it.
PREFLIGHT_PROFILE_FILE="${PREFLIGHT_PROFILE_FILE:-$DOTFILES_DIR/.local/.profile}"

OPT_JSON=0
OPT_QUARANTINE=0
OPT_SMOKE=0

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)       OPT_JSON=1 ;;
      --quarantine) OPT_QUARANTINE=1 ;;
      --smoke)      OPT_SMOKE=1 ;;
      -h|--help)
        cat <<'USAGE'
preflight.sh — verify configured assets actually work

  --json         machine-readable output (schema 1)
  --quarantine   disable failing MCP servers (backs up first)
  --smoke        also run tests/smoke/ for assets that passed
  -h, --help     this message
USAGE
        exit 0 ;;
      *)
        echo "unknown option: $1" >&2
        exit 2 ;;
    esac
    shift
  done
}

# On-disk field order: class|name|verdict|containable|detail. Detail is
# stored LAST — not in the add_finding(class, name, verdict, detail,
# containable) call order — because `read` assigns the remainder of the
# line to its final variable, so a detail containing literal `|` survives
# intact instead of shifting containable out of position.
FINDINGS=()

CHECKER_BROKEN=0
CHECKER_REASON=""
MCP_TIMED_OUT=0

add_finding() {
  # Public signature stays (class, name, verdict, detail, containable) — no
  # call site moves. Only the stored order changes: detail ($4) goes last.
  FINDINGS+=("$1|$2|$3|$5|$4")
}

# Every jq call against $CLAUDE_JSON / $SETTINGS_JSON elsewhere in this script
# is `2>/dev/null`, on purpose: a *missing* file just means "nothing
# configured" and must stay non-fatal. But that same tolerance means a file
# that exists and is simply corrupt gets swallowed identically — whole
# classes (mcp cross-reference, env, hooks) silently produce zero findings
# and the run looks clean. Validate both files once, up front, and turn a
# malformed-but-present file into an explicit `fail` finding naming the file
# and what it takes down, instead of letting it evaporate.
validate_configs() {
  if [ -f "$CLAUDE_JSON" ] && ! jq -e . "$CLAUDE_JSON" >/dev/null 2>&1; then
    add_finding config "$CLAUDE_JSON" fail "malformed JSON — mcp cross-reference and env probes cannot run" no
  fi
  if [ -f "$SETTINGS_JSON" ] && ! jq -e . "$SETTINGS_JSON" >/dev/null 2>&1; then
    add_finding config "$SETTINGS_JSON" fail "malformed JSON — hooks probe cannot run" no
  fi
}

# Count findings matching a verdict.
count_verdict() {
  local want="$1" n=0 f
  for f in ${FINDINGS+"${FINDINGS[@]}"}; do
    [ "$(cut -d'|' -f3 <<<"$f")" = "$want" ] && n=$((n + 1))
  done
  echo "$n"
}

# Probe every MCP server with a single `claude mcp list`. One invocation covers
# all servers in ~90s; per-server probing would cost ~90s each.
# Run a command under a time limit, portably.
#
# `timeout` is GNU coreutils. Stock macOS does not ship it -- it appears only
# where someone has run `brew install coreutils`, which is why this script
# worked on the author's Mac and nowhere else: without it, every `timeout ...`
# call returned 127 and the MCP probe silently produced no findings at all.
#
# Order: coreutils under either name, then perl, which every macOS has. Perl's
# alarm kills with SIGALRM (exit 142); remapped to 124 so callers keep reading
# one number for "timed out". Every branch escalates to SIGKILL after a 10 s
# grace: a child stopped by SIGTTIN/SIGTTOU (e.g. run from a hook without a
# controlling terminal) never acts on SIGTERM, so TERM alone can hang forever.
# If none exist, run uncapped rather than not at
# all, and say so once -- a slow probe beats a missing one.
PREFLIGHT_TIMEOUT_WARNED=0
with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 10 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 10 "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then
    # perl forks and reaps rather than alarm+exec: an alarm survives exec, so
    # the child would die of SIGALRM and the shell would print "Alarm clock" to
    # stderr -- which callers capture with 2>&1 and would file as a finding.
    # Handling the signal in the parent keeps stderr clean and returns 124.
    perl -e '
      my $s = shift;
      my $pid = fork(); defined $pid or exit 127;
      if ($pid == 0) { exec @ARGV or exit 127; }
      $SIG{ALRM} = sub {
        kill "TERM", $pid; kill "CONT", $pid; sleep 10;
        kill "KILL", $pid; waitpid($pid, 0); exit 124;
      };
      alarm $s; waitpid($pid, 0); alarm 0;
      exit($? >> 8);
    ' "$secs" "$@"
  else
    if [ "$PREFLIGHT_TIMEOUT_WARNED" -eq 0 ]; then
      echo "preflight: no timeout, gtimeout or perl — probes run uncapped" >&2
      PREFLIGHT_TIMEOUT_WARNED=1
    fi
    "$@"
  fi
}

probe_mcp() {
  local out rc line name detail
  local seen_names=""

  # No `command -v claude` guard here: check_preconditions() already verified
  # `claude` is on PATH before main() ever calls probe_mcp, and exited 2 if
  # not. A duplicate guard here could never fire — see main()'s single
  # CHECKER_BROKEN check right after check_preconditions.
  out=$(with_timeout "$MCP_TIMEOUT" claude mcp list </dev/null 2>&1)
  rc=$?

  # 124 is `timeout` killing the child. Every server becomes UNKNOWN — never
  # FAIL. Auto-quarantining a whole toolchain on a network blip is the worst
  # outcome this script can produce.
  #
  # Word these findings as UNMEASURED, not as a failed handshake. One
  # `claude mcp list` covers every server, so when it is killed nothing is
  # known about any individual server — the slowest one alone can blow the
  # budget while the rest are healthy. Claiming "no handshake" per server
  # reports an observation that was never made, and sends whoever reads the
  # report debugging servers that are fine. Rows are still emitted per server
  # so they stay visible; only the claim changes.
  if [ "$rc" -eq 124 ]; then
    MCP_TIMED_OUT=1
    local key
    while IFS= read -r key; do
      [ -n "$key" ] && add_finding mcp "$key" unknown "not measured — shared probe timed out after ${MCP_TIMEOUT}s" no
    done < <(jq -r '.mcpServers // {} | keys[]' "$CLAUDE_JSON" 2>/dev/null)
    return
  fi

  while IFS= read -r line; do
    case "$line" in
      *"✔ Connected"*)
        name="${line%%: *}"
        add_finding mcp "$name" pass "connected" no
        seen_names="$seen_names|$name|"
        ;;
      *"Needs authentication"*)
        name="${line%%: *}"
        add_finding mcp "$name" unknown "needs authentication" no
        seen_names="$seen_names|$name|"
        ;;
      *"✘ Failed to connect"*)
        name="${line%%: *}"
        detail="${line#*✘ }"
        add_finding mcp "$name" fail "$detail" yes
        seen_names="$seen_names|$name|"
        ;;
      *) continue ;;
    esac
  done <<<"$out"

  # Cross-reference against configured servers: any key present in
  # $CLAUDE_JSON that produced no finding above was silently absent from
  # `claude mcp list` output (or emitted a status line none of the case arms
  # recognize). That's still an observable gap, not a clean bill of health —
  # report it as `unknown` (never `fail`: we don't know it's broken, only
  # that we couldn't observe it) so it can't be auto-quarantined.
  local cfg_key quarantined_at reason
  while IFS= read -r cfg_key; do
    [ -n "$cfg_key" ] || continue
    case "$seen_names" in
      *"|$cfg_key|"*) continue ;;
    esac
    add_finding mcp "$cfg_key" unknown "configured but absent from claude mcp list output" no
  done < <(jq -r '.mcpServers // {} | keys[]' "$CLAUDE_JSON" 2>/dev/null)

  # Servers preflight quarantined itself (see apply_quarantine) are out of
  # mcpServers and parked in $QUARANTINE_JSON. Report them from there, so one
  # quarantined last run reads as a known, dated decision rather than
  # vanishing. Verdict stays `unknown`: a quarantined server must never become
  # containable again. One re-added by `setup.sh add` is configured again and
  # is reported by the probes above instead.
  while IFS=$'\t' read -r cfg_key quarantined_at reason; do
    [ -n "$cfg_key" ] || continue
    jq -e --arg k "$cfg_key" '.mcpServers // {} | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1 && continue
    case "$seen_names" in
      *"|$cfg_key|"*) continue ;;
    esac
    add_finding mcp "$cfg_key" unknown "quarantined by preflight on $quarantined_at: ${reason:-no reason recorded}" no
  done < <(jq -r '.servers // {} | to_entries[]
                  | [.key, (.value.quarantinedAt // "an unknown date"), (.value.reason // "")] | @tsv' \
             "$QUARANTINE_JSON" 2>/dev/null)
}

# Mandated CLIs. Missing ones cannot be contained — there is nothing to disable.
probe_clis() {
  local cli profile
  profile=$(cat "$PREFLIGHT_PROFILE_FILE" 2>/dev/null)
  for cli in "${MANDATED_CLIS[@]}"; do
    [ "$profile" = "vps" ] && [ "$cli" = "agent-browser" ] && continue
    if command -v "$cli" >/dev/null 2>&1; then
      add_finding cli "$cli" pass "on PATH" no
    else
      add_finding cli "$cli" fail "not on PATH — CLAUDE.md names it required" no
    fi
  done
}

# Value of a variable from the env file, falling back to the environment.
# Empty when neither holds it.
env_var_value() {
  local var="$1" val=""
  if [ -f "$ENV_FILE" ]; then
    val=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${var}=" "$ENV_FILE" 2>/dev/null | tail -1 | sed -E 's/^[^=]*=//' | tr -d '"'"'"' ')
  fi
  [ -z "$val" ] && val="${!var:-}"
  printf '%s' "$val"
}

# Is a variable set to a non-empty value in the env file or the environment?
env_var_set() {
  [ -n "$(env_var_value "$1")" ]
}

# Is the given $CLAUDE_JSON mcpServers key present? A missing or malformed
# $CLAUDE_JSON simply means "not configured" — jq's failure is swallowed the
# same way probe_mcp already swallows it, so a broken file can never abort
# the run.
integration_configured() {
  jq -e --arg k "$1" '(.mcpServers // {}) | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1
}

# Env-var services declared by INTEGRATIONS (key_var and extra_vars). Only
# integrations actually configured in $CLAUDE_JSON are checked: an
# integration that was deliberately never wired up (or removed) has nothing
# to report on, and flagging it forever produces a checker nobody trusts.
probe_env() {
  local entry name needs_key key_var extra_vars missing key baked
  for entry in "${INTEGRATIONS[@]}"; do
    IFS='|' read -r name _ needs_key key_var _ extra_vars _ <<<"$entry"
    [ "$needs_key" = "yes" ] || continue

    key="$(mcp_key_for "$name")"
    integration_configured "$key" || continue

    missing=""
    if [ -n "$key_var" ] && ! env_var_set "$key_var"; then
      missing="$key_var"
    fi
    if [ -n "$extra_vars" ] && ! env_var_set "$extra_vars"; then
      missing="${missing:+$missing, }$extra_vars"
    fi

    # A stdio MCP server launches with the key baked into ~/.claude.json, not
    # the one in ~/.claude/.env. Those two drift: setup.sh used to snapshot the
    # key at prompt time and never refresh it, so a host could show a perfectly
    # valid key here while every call came back 401. Compare what actually
    # ships. http/sse servers keep the secret in a header and are left alone.
    baked=$(jq -r --arg k "$key" --arg v "$key_var" \
      '.mcpServers[$k].env[$v] // empty' "$CLAUDE_JSON" 2>/dev/null)

    if [ -n "$missing" ]; then
      add_finding env "$name" fail "unset: $missing" no
    elif [ -n "$baked" ] && [ "$baked" != "$(env_var_value "$key_var")" ]; then
      add_finding env "$name" fail \
        "${key_var} in ~/.claude.json differs from ~/.claude/.env — run ./setup.sh update" no
    else
      add_finding env "$name" pass "configured" no
    fi
  done
}

# Hook scripts referenced by settings.json must exist and be executable.
probe_hooks() {
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ ! -e "$path" ]; then
      add_finding hook "$path" fail "hook path does not exist" no
    elif [ ! -x "$path" ]; then
      add_finding hook "$path" fail "hook exists but is not executable" no
    else
      add_finding hook "$path" pass "exists and is executable" no
    fi
  done < <(jq -r '[.hooks // {} | .. | objects | .command? // empty] | .[]' "$SETTINGS_JSON" 2>/dev/null \
             | awk '{print $1}' | grep -E '^/|^\$HOME|^~' | sed "s|^~|$HOME|; s|^\$HOME|$HOME|")
}

# Marketplace plugins: presence, liveness, and FUNCTION.
#
# This class exists because the other probes structurally cannot see a plugin
# that is connected and still not working — see PLUGIN_ASSETS in
# lib/integrations.sh for the case that produced it. probe_mcp asks whether a
# server answers a handshake; it has no way to ask whether the thing behind
# that handshake is still doing its job.
#
# Ordered presence -> liveness -> function, and each stage `continue`s on
# failure: a missing CLI has no health to report, and a plugin whose doctor is
# failing will produce a stale ledger as a CONSEQUENCE. Reporting both would
# bury the cause under its own symptom.
probe_plugins() {
  local spec name cli health ledger stale repair out detail last fails age
  [ -n "$PLUGIN_SPECS" ] || return
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    IFS='|' read -r name cli health ledger stale repair <<<"$spec"

    # Presence. A real finding on its own: an absent CLI is what sends
    # `claude-mem restart` through npx, which stops to prompt for a download
    # at precisely the moment you are trying to recover something.
    if [ -n "$cli" ] && ! command -v "$cli" >/dev/null 2>&1; then
      add_finding plugin "$name" fail "$cli not on PATH — recovery commands fall through to npx" no
      continue
    fi

    # Liveness. The plugin's own doctor knows its dependencies; a non-zero
    # exit means a REQUIRED check failed, and its ✗ line names which one.
    # A fault with a known fix is repaired here and re-probed, rather than
    # reported with the fix for a human to copy. Fault-only: the repair
    # never runs while the health check passes. Progress goes to stderr so
    # --json stdout stays a single document.
    if [ -n "$health" ]; then
      if ! out=$(with_timeout 60 bash -c "$health" 2>&1); then
        detail=$(printf '%s' "$out" | grep -F '✗' | head -1 | sed 's/^[[:space:]]*//')
        detail="${detail:-health check failed: $health}"
        if [ -z "$repair" ]; then
          add_finding plugin "$name" fail "$detail" no
          continue
        fi
        echo "preflight: $name — $detail; running: $repair" >&2
        if with_timeout 120 bash -c "$repair" >/dev/null 2>&1 \
            && with_timeout 60 bash -c "$health" >/dev/null 2>&1; then
          echo "preflight: repaired $name" >&2
        else
          add_finding plugin "$name" fail "$detail (repair did not clear it: $repair)" no
          continue
        fi
      fi
    fi

    [ -n "$ledger" ] || continue
    if [ ! -f "$ledger" ]; then
      add_finding plugin "$name" unknown "no ledger at $ledger — cannot tell whether it is working" no
      continue
    fi

    # Function. The ledger only moves when the plugin is given work: claude-mem
    # writes it per observation, and a host nobody has used since yesterday
    # has an old lastSuccessAt with nothing attempted since. So age alone
    # cannot say "broken" — it said so for a VPS idle 33 h while the same
    # plugin passed on a desktop in daily use (2026-11-02). What does say it
    # is an error newer than the last success: a success resets
    # consecutiveFailures and stamps lastSuccessAt but never clears
    # lastErrorAt, so lastErrorAt > lastSuccessAt means work was offered and
    # lost. Stale + failing-since is not working; stale + nothing-since is
    # idle, which a restart cannot launder into anything else either.
    last=$(jq -r '.lastSuccessAt // empty' "$ledger" 2>/dev/null)
    fails=$(jq -r '.consecutiveFailures // 0' "$ledger" 2>/dev/null)
    lasterr=$(jq -r '.lastErrorAt // 0' "$ledger" 2>/dev/null)
    if [ -z "$last" ]; then
      add_finding plugin "$name" unknown "no successful run ever recorded in $ledger" no
      continue
    fi
    age=$(( $(date +%s) - last / 1000 ))
    failing=no
    if [ "${fails:-0}" -gt 0 ] || [ "${lasterr:-0}" -gt "$last" ]; then failing=yes; fi
    if [ "$failing" = yes ] && [ "$age" -ge "${stale:-21600}" ]; then
      add_finding plugin "$name" fail "not working: last success ${age}s ago, ${fails} consecutive failures" no
    elif [ "$failing" = yes ]; then
      add_finding plugin "$name" unknown "failing now: ${fails} consecutive, last success ${age}s ago" no
    elif [ "$age" -ge "${stale:-21600}" ]; then
      add_finding plugin "$name" pass "idle; last success ${age}s ago, nothing failed since" no
    else
      add_finding plugin "$name" pass "working; last success ${age}s ago" no
    fi
  done <<<"$PLUGIN_SPECS"
}

# Repo-owned skills: frontmatter parses, name matches directory, referenced
# relative paths exist.
probe_skills() {
  local skill_md dir name declared ref
  [ -d "$SKILLS_DIR" ] || return
  while IFS= read -r skill_md; do
    dir="$(dirname "$skill_md")"
    name="$(basename "$dir")"

    if ! grep -q '^---' < <(head -1 "$skill_md"); then
      add_finding skill "$name" fail "SKILL.md has no frontmatter block" no
      continue
    fi

    # One pattern per quote style: BSD sed -E ignores a backreference in the
    # pattern (\1 matching the opening quote), so `name: "x"` stayed quoted.
    declared=$(sed -n '2,/^---/p' "$skill_md" | grep -E '^name:' | head -1 \
      | sed -E "s/^name:[[:space:]]*//; s/[[:space:]]+\$//; s/^\"(.*)\"\$/\1/; s/^'(.*)'\$/\1/")
    if [ -n "$declared" ] && [ "$declared" != "$name" ]; then
      add_finding skill "$name" fail "frontmatter name '$declared' does not match directory" no
      continue
    fi

    # Markdown links to relative paths inside the skill directory. Fenced
    # blocks are stripped first: a skill that documents its own output format
    # writes placeholder links like `[Tab title](url)` inside an example, and
    # scanning those reports a dead reference for a file nobody meant to ship.
    local missing_ref=""
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      [ -e "$dir/$ref" ] || missing_ref="$ref"
    done < <(awk '/^[[:space:]]*```/ { fence = !fence; next } !fence' "$skill_md" 2>/dev/null \
               | grep -oE '\]\([a-zA-Z0-9._/-]+\)' \
               | sed -E 's/^\]\(//; s/\)$//' | grep -vE '^https?:')

    if [ -n "$missing_ref" ]; then
      add_finding skill "$name" fail "references $missing_ref (missing)" no
    else
      add_finding skill "$name" pass "parses, references resolve" no
    fi
  done < <(find "$SKILLS_DIR" -maxdepth 2 -name SKILL.md 2>/dev/null)
}

# Repo-owned symlinks. Two failure modes, both silent today:
#   dangling            — target does not resolve (the aorus7 incident)
#   stale but resolving — resolves into a DIFFERENT ai-dotfiles checkout.
#     Had the old checkout survived the move, every link would have resolved
#     and a dangling-only check would have reported a clean machine.
probe_links() {
  local dir path
  local IFS_SAVE="$IFS"
  # set -f around both splits: an unquoted `set --` glob-expands any `*`,
  # `?`, or `[...]` character in a configured path, which a colon-split list
  # has no other way to suppress.
  set -f
  IFS=':'
  set -- $PREFLIGHT_LINK_DIRS
  IFS="$IFS_SAVE"
  set +f
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    [ -d "$dir" ] || continue
    for path in "$dir"/*; do
      [ -L "$path" ] || continue
      _probe_one_link "$path"
    done
  done
  set -f
  IFS=':'
  set -- $PREFLIGHT_LINK_FILES
  IFS="$IFS_SAVE"
  set +f
  for path in "$@"; do
    [ -n "$path" ] || continue
    [ -L "$path" ] || continue
    _probe_one_link "$path"
  done
}

_probe_one_link() {
  local path="$1" target name abs
  # <parent-dir>/<name>, not a bare basename: hooks/x.sh and scripts/x.sh
  # would otherwise collide under one label, silently hiding one of the two
  # from the report.
  name="$(basename "$(dirname "$path")")/$(basename "$path")"
  target=$(readlink "$path")
  if [ ! -e "$path" ]; then
    add_finding link "$name" fail "dangling -> $target" no
    return
  fi
  # Classify the RESOLVED target, not the literal link text. Both branches
  # normalize through `pwd -P`, not just the relative one: setup.sh/update.sh
  # write absolute targets via logical `pwd`, so on a host reached through a
  # symlinked ancestor (symlinked $HOME, a mounted /Users, /tmp -> /private/tmp)
  # a literal absolute target would carry that symlinked text while
  # $PREFLIGHT_DOTFILES_DIR (from this script's own `pwd -P`) is fully
  # resolved — the two would then never prefix-match and every healthy
  # absolute link would misreport as "stale but resolving". A relative target
  # like ../../checkout/scripts/x.sh additionally never string-matches an
  # absolute path at all, so it must be resolved against the link's own
  # directory first. The `cd` is safe here — a dangling link already returned
  # above, so the target's directory exists. CDPATH= keeps `cd` from printing
  # an unexpected path or matching a directory outside the intended tree when
  # the caller's environment has CDPATH set.
  case "$target" in
    /*) abs="$(CDPATH='' cd "$(dirname "$target")" && pwd -P)/$(basename "$target")" ;;
    *)  abs="$(CDPATH='' cd "$(dirname "$path")" && CDPATH='' cd "$(dirname "$target")" && pwd -P)/$(basename "$target")" ;;
  esac
  case "$abs" in
    "$PREFLIGHT_DOTFILES_DIR"|"$PREFLIGHT_DOTFILES_DIR"/*)
      add_finding link "$name" pass "current checkout" no ;;
    */ai-dotfiles/*)
      add_finding link "$name" fail "stale but resolving -> $target" no ;;
    *)
      add_finding link "$name" pass "not repo-owned" no ;;
  esac
}

# The checker's own dependencies. Missing ones mean exit 2 — "could not run" —
# which must never be confused with exit 1, "ran and found failures".
check_preconditions() {
  local missing=()
  command -v jq >/dev/null 2>&1 || missing+=("jq")
  command -v claude >/dev/null 2>&1 || missing+=("claude")
  if [ ${#missing[@]} -gt 0 ]; then
    CHECKER_BROKEN=1
    CHECKER_REASON="missing required tools: ${missing[*]}"
  fi
}

# Print all findings for one class. Passes collapse onto a single line, so a
# clean report stays skimmable. Body is buffered so the header can print first
# with the correct total.
render_class() {
  local class="$1" label="$2" f c n v d passes=() total=0 body=""
  for f in ${FINDINGS+"${FINDINGS[@]}"}; do
    IFS='|' read -r c n v _ d <<<"$f"
    [ "$c" = "$class" ] || continue
    total=$((total + 1))
    case "$v" in
      pass)     passes+=("$n") ;;
      fail)     body+="$(printf '  ✘ %-18s %s' "$n" "$d")"$'\n' ;;
      unknown)  body+="$(printf '  ! %-18s %s' "$n" "$d")"$'\n' ;;
      untested) body+="$(printf '  · %-18s untested — %s' "$n" "$d")"$'\n' ;;
    esac
  done
  [ "$total" -eq 0 ] && return
  printf '\n%-40s %3d\n' "$label" "$total"
  if [ ${#passes[@]} -gt 0 ]; then
    printf '  ✔ %s\n' "${passes[*]}"
  fi
  [ -n "$body" ] && printf '%s' "$body"
}

render_human() {
  local pass fail unknown untested total containable f v c
  pass=$(count_verdict pass)
  fail=$(count_verdict fail)
  unknown=$(count_verdict unknown)
  untested=$(count_verdict untested)
  total=$(( pass + fail + unknown + untested ))

  printf 'PREFLIGHT  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"

  render_class config "CONFIG FILES"
  render_class mcp   "MCP SERVERS"
  render_class cli   "MANDATED CLIS"
  # Directly after MCP SERVERS on purpose: this is the section that says
  # whether an asset listed as ✔ Connected up there is actually working.
  render_class plugin "PLUGIN HEALTH"
  render_class env   "ENV-VAR SERVICES"
  render_class hook  "HOOKS & SCRIPTS"
  render_class skill "REPO SKILLS"
  render_class link  "REPO LINKS"
  render_class smoke "SMOKE"

  containable=0
  for f in ${FINDINGS+"${FINDINGS[@]}"}; do
    IFS='|' read -r _ _ v c _ <<<"$f"
    [ "$v" = "fail" ] && [ "$c" = "yes" ] && containable=$((containable + 1))
  done

  printf '\n%s\n' "────────────────────────────────────────────"
  printf '%d assets · %d pass · %d fail · %d unknown\n' "$total" "$pass" "$fail" "$unknown"
  if [ "$containable" -gt 0 ]; then
    printf 'contain %d of %d:  just preflight --quarantine\n' "$containable" "$fail"
  fi
  if [ "$(( fail - containable ))" -gt 0 ]; then
    printf '%d failures need you — not containable\n' "$(( fail - containable ))"
  fi
}

render_json() {
  local f c n v d cont
  {
    printf '{"schema":1,'
    printf '"ranAt":"%s",' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '"tier":%d,' "$(( OPT_SMOKE ? 3 : 2 ))"
    printf '"summary":{"assets":%d,"pass":%d,"fail":%d,"unknown":%d,"untested":%d},' \
      "${#FINDINGS[@]}" "$(count_verdict pass)" "$(count_verdict fail)" \
      "$(count_verdict unknown)" "$(count_verdict untested)"
    printf '"assets":['
    local first=1
    for f in ${FINDINGS+"${FINDINGS[@]}"}; do
      IFS='|' read -r c n v cont d <<<"$f"
      [ "$first" -eq 0 ] && printf ','
      first=0
      printf '{"class":%s,"name":%s,"verdict":%s,"detail":%s,"containable":%s}' \
        "$(jq -Rn --arg x "$c" '$x')" \
        "$(jq -Rn --arg x "$n" '$x')" \
        "$(jq -Rn --arg x "$v" '$x')" \
        "$(jq -Rn --arg x "$d" '$x')" \
        "$([ "$cont" = "yes" ] && echo true || echo false)"
    done
    printf ']}'
  } | jq .
}

# Disable failing MCP servers, recording why and when. Only class=mcp with
# verdict=fail and containable=yes is eligible: UNKNOWN is never quarantined,
# because "needs authentication" is an unfinished setup, not a fault.
#
# All human-readable output goes to stderr: `preflight.sh --json --quarantine`
# must still emit nothing but the JSON document on stdout (see render_json).
apply_quarantine() {
  local f c n v d cont applied=0 failed=0 backup_done=0 backup ts
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

  for f in ${FINDINGS+"${FINDINGS[@]}"}; do
    IFS='|' read -r c n v cont d <<<"$f"
    [ "$c" = "mcp" ] && [ "$v" = "fail" ] && [ "$cont" = "yes" ] || continue
    jq -e --arg k "$n" '.mcpServers | has($k)' "$CLAUDE_JSON" >/dev/null 2>&1 || continue

    # Backed up at most once per run, regardless of how many servers below
    # fail to write: `applied` only counts successful writes, so gating the
    # backup on it re-ran the cp/banner once per failing server.
    if [ "$backup_done" -eq 0 ]; then
      # mktemp (not a bare date-stamped name) so two runs in the same second
      # never collide and silently clobber the first backup. Same directory
      # as $CLAUDE_JSON. No ".bak" suffix on the template: BSD mktemp (macOS)
      # only randomizes a trailing run of X's — anything after them (e.g.
      # ".XXXXXX.bak") is taken literally and NOT substituted, unlike GNU
      # mktemp. Keeping the X's as the last characters is what's portable.
      # (Also deliberately not `mv`-based: apply_quarantine's own `mv` stub
      # test below shadows `mv` to always fail, and that must only affect the
      # per-server rename, not backup creation.)
      backup="$(mktemp "${CLAUDE_JSON}.preflight-$(date '+%Y%m%d_%H%M%S').XXXXXX")" || {
        echo "preflight: could not create a backup path for $CLAUDE_JSON — aborting quarantine" >&2
        return
      }
      if ! cp "$CLAUDE_JSON" "$backup"; then
        echo "preflight: could not back up $CLAUDE_JSON to $backup — aborting quarantine" >&2
        rm -f "$backup"
        return
      fi
      printf '\nQUARANTINE\n  backed up %s\n' "$backup" >&2
      backup_done=1
    fi

    # Claude Code has no per-server off switch, so containing a server means
    # taking it out of mcpServers. Its config is parked in $QUARANTINE_JSON
    # first, so the removal below never loses it: if that write fails, nothing
    # has changed; if the removal fails, the record is inert because the
    # server is still configured. Temp files sit beside their targets (not in
    # $TMPDIR) so each `mv` is an atomic rename on one filesystem.
    local qtmp tmp
    qtmp="$(mktemp "${QUARANTINE_JSON}.XXXXXX")"
    # Preserve an existing quarantinedAt so re-running is idempotent.
    if ! jq -n --arg k "$n" --arg r "$d" --arg t "$ts" \
          --slurpfile cfg "$CLAUDE_JSON" \
          --slurpfile q <(cat "$QUARANTINE_JSON" 2>/dev/null || echo '{}') '
      ($q[0] // {}) as $q
      | $q
      | .servers[$k] = {
          quarantinedAt: ($q.servers[$k].quarantinedAt // $t),
          reason: $r,
          server: $cfg[0].mcpServers[$k]
        }
    ' > "$qtmp" || ! mv "$qtmp" "$QUARANTINE_JSON"; then
      echo "preflight: could not record $n in $QUARANTINE_JSON — leaving it untouched" >&2
      rm -f "$qtmp"
      failed=$((failed + 1))
      continue
    fi

    tmp="$(mktemp "${CLAUDE_JSON}.XXXXXX")"
    if ! jq --arg k "$n" 'del(.mcpServers[$k])' "$CLAUDE_JSON" > "$tmp" \
        || ! mv "$tmp" "$CLAUDE_JSON"; then
      echo "preflight: could not remove $n from $CLAUDE_JSON — leaving it untouched" >&2
      rm -f "$tmp"
      failed=$((failed + 1))
      continue
    fi

    printf '  → %-18s moved to %s\n' "$n" "$QUARANTINE_JSON" >&2
    applied=$((applied + 1))
  done

  if [ "$applied" -eq 0 ] && [ "$failed" -eq 0 ]; then
    printf '\nQUARANTINE\n  nothing containable\n' >&2
  elif [ "$applied" -eq 0 ]; then
    printf '\nQUARANTINE\n  %d write(s) failed — nothing was contained\n' "$failed" >&2
  else
    printf '  %d contained · re-enable with ./setup.sh add <name>\n' "$applied" >&2
    [ "$failed" -gt 0 ] && printf '  %d write(s) failed — see errors above\n' "$failed" >&2
  fi
}

# Tier 3. Runs only for assets whose tier-2 verdict is pass — smoke-testing a
# server that never connected buries the root cause under cascading noise.
#
# Findings only — no stdout output here. Both renderers must see identical
# tier-3 results (render_json snapshots FINDINGS once; a document claiming
# "tier":3 must actually carry smoke findings), and a --json run's stdout
# must stay a single JSON document, so run_smoke cannot print human text of
# its own. render_human's render_class call is what makes smoke results
# visible in human mode; render_json's existing FINDINGS loop picks them up
# automatically.
run_smoke() {
  local f c n v script rc out
  [ -d "$SMOKE_DIR" ] || return

  for f in ${FINDINGS+"${FINDINGS[@]}"}; do
    IFS='|' read -r c n v _ _ <<<"$f"
    [ "$v" = "pass" ] || continue
    script="$SMOKE_DIR/${c}-${n}.sh"
    if [ ! -x "$script" ]; then
      add_finding smoke "$n" untested "no smoke test" no
      continue
    fi
    out=$(with_timeout 60 bash "$script" 2>&1); rc=$?
    if [ "$rc" -eq 0 ]; then
      add_finding smoke "$n" pass "smoke ok" no
    else
      add_finding smoke "$n" fail "${c}-${n}.sh exit $rc: $(head -1 <<<"$out")" no
    fi
  done
}

main() {
  parse_args "$@"
  check_preconditions
  if [ "$CHECKER_BROKEN" -eq 1 ]; then
    echo "preflight could not run: $CHECKER_REASON" >&2
    exit 2
  fi

  validate_configs

  # Nothing renders until every probe finishes, and `claude mcp list` alone
  # runs 40s+ — a silent wait that reads as a hang. Terminal-only, so --json
  # and captured runs see exactly what they did before.
  progress() { [ -t 2 ] && echo "  … $1 [$(date '+%H:%M:%S')]" >&2; return 0; }

  progress "probing MCP servers via claude mcp list (up to ${MCP_TIMEOUT}s)"
  probe_mcp
  probe_clis
  progress "checking plugin health"
  probe_plugins
  probe_env
  probe_hooks
  probe_skills
  probe_links

  if [ "$MCP_TIMED_OUT" -eq 1 ]; then
    # stderr, not stdout: --json callers pipe stdout straight into `jq` and
    # must see nothing but the JSON object there.
    echo "MCP probe (\`claude mcp list\`) timed out after ${MCP_TIMEOUT}s — no server was measured, none is known to be broken." >&2
    echo "A cold npx/uvx cache makes the first run slow; re-run, or raise PREFLIGHT_MCP_TIMEOUT." >&2
  fi

  # Tier 3 must run — and its findings land in FINDINGS — before either
  # renderer executes. run_smoke() only checked pass-verdicts that existed
  # up to this point, so calling it here still runs smoke tests only for
  # assets whose tier-2 verdict is pass.
  if [ "$OPT_SMOKE" -eq 1 ]; then
    run_smoke
  fi

  if [ "$OPT_JSON" -eq 1 ]; then
    render_json
  else
    render_human
  fi

  if [ "$OPT_QUARANTINE" -eq 1 ]; then
    apply_quarantine
  fi

  [ "$(count_verdict fail)" -gt 0 ] && exit 1
  exit 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
