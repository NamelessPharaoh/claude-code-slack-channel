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
#    A failure here is logged and the token step still runs.
plugin='slack-channel@local-slack'
has_line() { printf '%s\n' "$1" | grep -Ex "[[:space:]]*> $2[[:space:]]*" >/dev/null; }
plugins="$(claude plugin list 2>/dev/null || true)"
if ! has_line "$plugins" "$plugin"; then
  markets="$(claude plugin marketplace list 2>/dev/null || true)"
  if ! has_line "$markets" 'local-slack' && ! claude plugin marketplace add "$market" >/dev/null 2>&1; then
    echo "[session-start] could not register the local-slack marketplace" >&2
  elif claude plugin install "$plugin" --scope user >/dev/null 2>&1; then
    echo "[session-start] installed $plugin" >&2
  else
    echo "[session-start] could not install $plugin" >&2
  fi
  plugins="$(claude plugin list 2>/dev/null || true)"
fi

# 2b. Keep the plugin disabled unless SLACK_CLOUD_PLUGIN=enabled.
#     Channels can't run in a cloud session, yet an enabled copy still opens
#     a Socket Mode connection and Slack spreads events across every open
#     connection, so it would take messages meant for a real bridge.
status="$(printf '%s\n' "$plugins" | awk -v p="$plugin" '$0 ~ "> "p"$" {f=1; next} f && /Status:/ {print; exit}')"
if [ "${SLACK_CLOUD_PLUGIN:-disabled}" = "enabled" ]; then
  case "$status" in *disabled*) claude plugin enable "$plugin" >/dev/null 2>&1 || echo "[session-start] could not enable $plugin" >&2 ;; esac
else
  case "$status" in *enabled*) claude plugin disable "$plugin" >/dev/null 2>&1 || echo "[session-start] could not disable $plugin" >&2 ;; esac
fi

# 3. Token file, 0700 dir / 0600 file, written atomically.
#    Parses the existing file with the same rules as server.ts loadEnv()
#    (trim, skip blanks/#, first "=", strip matching quotes). A token that
#    already has a nonempty value is kept, so a /slack-channel:configure
#    rotation survives; only missing ones are filled from the environment,
#    after a prefix check. Other lines are copied unchanged. If the file
#    exists but can't be read, nothing is written. Values are never printed.
SLACK_STATE="$state" node - <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const dir = process.env.SLACK_STATE;
const file = path.join(dir, '.env');
const log = (m) => process.stderr.write(`[session-start] ${m}\n`);
const parse = (line) => {
  const t = line.trim();
  if (!t || t.startsWith('#')) return null;
  const eq = t.indexOf('=');
  if (eq < 0) return null;
  let v = t.slice(eq + 1).trim();
  if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) v = v.slice(1, -1);
  return { key: t.slice(0, eq).trim(), val: v };
};
// Tighten an existing install even when nothing needs filling.
try { if (fs.existsSync(dir)) fs.chmodSync(dir, 0o700); } catch {}
try { if (fs.existsSync(file)) fs.chmodSync(file, 0o600); } catch {}
let lines = [];
if (fs.existsSync(file)) {
  try {
    lines = fs.readFileSync(file, 'utf-8').split('\n');
  } catch (e) {
    log(`cannot read ${file} (${e.code}); left unchanged`);
    process.exit(0);
  }
}
const have = {};
for (const l of lines) { const kv = parse(l); if (kv) have[kv.key] = kv.val; }
const want = { SLACK_BOT_TOKEN: 'xoxb-', SLACK_APP_TOKEN: 'xapp-' };
const add = [];
for (const [key, prefix] of Object.entries(want)) {
  if (have[key]) continue;
  const v = process.env[key] || '';
  if (!v) { log(`${key} missing in ${file} and not set; not filled`); continue; }
  if (!v.startsWith(prefix)) { log(`${key} does not start with ${prefix}; not filled`); continue; }
  add.push(`${key}=${v}`);
}
if (!add.length) process.exit(0);
// Drop empty entries for the keys being filled; keep everything else verbatim.
const added = new Set(add.map((l) => l.slice(0, l.indexOf('='))));
const kept = lines.filter((l) => { const kv = parse(l); return !(kv && added.has(kv.key)); });
while (kept.length && kept[kept.length - 1] === '') kept.pop();
fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
fs.chmodSync(dir, 0o700);
const tmp = path.join(dir, `.env.${process.pid}.tmp`);
fs.writeFileSync(tmp, [...kept, ...add].join('\n') + '\n', { mode: 0o600, flag: 'wx' });
fs.chmodSync(tmp, 0o600);
fs.renameSync(tmp, file);
JS
