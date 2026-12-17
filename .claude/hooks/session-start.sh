#!/bin/bash
# Keep the slack-channel plugin installed in Claude Code cloud sessions.
# Cloud containers start clean, so every session re-registers a local
# marketplace that points at this checkout, installs the plugin if missing,
# and writes the token file from SLACK_BOT_TOKEN / SLACK_APP_TOKEN.
# Token values are never printed.
set -euo pipefail

if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

repo="${CLAUDE_PROJECT_DIR:-$(pwd)}"
market="$HOME/.claude/local-marketplace"
state="${SLACK_STATE_DIR:-$HOME/.claude/channels/slack}"

# 1. Local marketplace wrapping this checkout (the repo ships no marketplace.json).
mkdir -p "$market/.claude-plugin"
ln -sfn "$repo" "$market/slack-channel"
cat > "$market/.claude-plugin/marketplace.json" <<'JSON'
{"name":"local-slack","owner":{"name":"local"},"plugins":[{"name":"slack-channel","source":"./slack-channel","description":"Slack channel bridge from the cloned repo"}]}
JSON

# 2. Install the plugin only when it is missing. Capture the listings first
#    (no grep -q in a pipe under pipefail) and match whole "> name" lines.
has_line() { printf '%s\n' "$1" | grep -Ex "[[:space:]]*> $2[[:space:]]*" >/dev/null; }
plugins="$(claude plugin list 2>/dev/null || true)"
if ! has_line "$plugins" 'slack-channel@local-slack'; then
  markets="$(claude plugin marketplace list 2>/dev/null || true)"
  has_line "$markets" 'local-slack' || claude plugin marketplace add "$market" >/dev/null
  claude plugin install slack-channel@local-slack --scope user >/dev/null
  echo "[session-start] installed slack-channel@local-slack" >&2
fi

# 3. Token file, 0700 dir / 0600 file, written atomically.
#    Only fills in tokens the file lacks, so a rotation done with
#    /slack-channel:configure survives resume/clear/compact, and other keys
#    (SLACK_ACCESS_MODE, SLACK_SENDABLE_ROOTS, ...) are kept.
env_file="$state/.env"
if [ -f "$env_file" ] && grep -q '^SLACK_BOT_TOKEN=' "$env_file" && grep -q '^SLACK_APP_TOKEN=' "$env_file"; then
  exit 0
fi
bot="${SLACK_BOT_TOKEN:-}"
app="${SLACK_APP_TOKEN:-}"
if [ -z "$bot" ] || [ -z "$app" ]; then
  echo "[session-start] SLACK_BOT_TOKEN/SLACK_APP_TOKEN not set; skipped $env_file" >&2
  exit 0
fi
case "$bot" in xoxb-*) ;; *) echo "[session-start] SLACK_BOT_TOKEN does not start with xoxb-; skipped $env_file" >&2; exit 0 ;; esac
case "$app" in xapp-*) ;; *) echo "[session-start] SLACK_APP_TOKEN does not start with xapp-; skipped $env_file" >&2; exit 0 ;; esac
(
  umask 077
  mkdir -p "$state"
  chmod 700 "$state"
  tmp="$(mktemp "$state/.env.XXXXXX")"
  if [ -f "$env_file" ]; then
    grep -v -E '^(SLACK_BOT_TOKEN|SLACK_APP_TOKEN)=' "$env_file" > "$tmp" || true
  fi
  printf 'SLACK_BOT_TOKEN=%s\nSLACK_APP_TOKEN=%s\n' "$bot" "$app" >> "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$env_file"
)
