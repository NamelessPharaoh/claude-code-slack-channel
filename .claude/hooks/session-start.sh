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

# 2. Install the plugin only when it is missing.
if ! claude plugin list 2>/dev/null | grep -q 'slack-channel@local-slack'; then
  claude plugin marketplace list 2>/dev/null | grep -q 'local-slack' \
    || claude plugin marketplace add "$market" >/dev/null
  claude plugin install slack-channel@local-slack --scope user >/dev/null
  echo "[session-start] installed slack-channel@local-slack" >&2
fi

# 3. Token file, 0700 dir / 0600 file, written atomically. Skip if tokens unset.
if [ -n "${SLACK_BOT_TOKEN:-}" ] && [ -n "${SLACK_APP_TOKEN:-}" ]; then
  (
    umask 077
    mkdir -p "$state"
    chmod 700 "$state"
    tmp="$(mktemp "$state/.env.XXXXXX")"
    printf 'SLACK_BOT_TOKEN=%s\nSLACK_APP_TOKEN=%s\n' "$SLACK_BOT_TOKEN" "$SLACK_APP_TOKEN" > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$state/.env"
  )
else
  echo "[session-start] SLACK_BOT_TOKEN/SLACK_APP_TOKEN not set; skipped $state/.env" >&2
fi
