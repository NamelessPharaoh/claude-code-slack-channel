#!/bin/bash
# Keep the slack-channel plugin installed in Claude Code cloud sessions.
# Cloud containers start clean, so every session re-registers a local
# marketplace that points at this checkout, installs the plugin if missing,
# and writes the token file from SLACK_BOT_TOKEN / SLACK_APP_TOKEN.
# Token values are never printed.
#
# Cloud threads in a Claude Project don't run hooks from .claude/settings.json
# (https://code.claude.com/docs/en/claude-projects). There, run it by hand:
#   CLAUDE_CODE_REMOTE=true .claude/hooks/session-start.sh
set -euo pipefail

if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

repo="${CLAUDE_PROJECT_DIR:-$(pwd)}"
market="$HOME/.claude/ccsc-cloud-marketplace"
state="${SLACK_STATE_DIR:-$HOME/.claude/channels/slack}"

# 1. Local marketplace wrapping this checkout (the repo ships no marketplace.json).
#    Only this hook writes this directory, so replacing the manifest is safe.
mkdir -p "$market/.claude-plugin"
ln -sfn "$repo" "$market/slack-channel"
cat > "$market/.claude-plugin/marketplace.json" <<'JSON'
{"name":"local-slack","owner":{"name":"local"},"plugins":[{"name":"slack-channel","source":"./slack-channel","description":"Slack channel bridge from the cloned repo"}]}
JSON

# 2. Install the plugin only when it is missing. State comes from
#    `claude plugin list --json`; a failure here is logged and the token
#    step still runs.
plugin='slack-channel@local-slack'
plugin_state() {  # prints missing | enabled | disabled | error
  local out
  out="$(claude plugin list --json 2>/dev/null)" || { echo error; return; }
  printf '%s' "$out" | node -e '
    let a; try { a = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { a = null; }
    if (!Array.isArray(a)) { console.log("error"); process.exit(0); }
    const p = a.find((x) => x.id === process.argv[1]);
    console.log(!p ? "missing" : p.enabled ? "enabled" : "disabled");' "$plugin" || echo error
}
# Whose marketplace holds the local-slack name: missing | ours | other | error.
market_state() {
  local out
  out="$(claude plugin marketplace list --json 2>/dev/null)" || { echo error; return; }
  printf '%s' "$out" | node -e '
    const fs = require("fs");
    const real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
    let a; try { a = JSON.parse(fs.readFileSync(0, "utf8")); } catch { a = null; }
    if (!Array.isArray(a)) { console.log("error"); process.exit(0); }
    const m = a.find((x) => x.name === "local-slack");
    const ours = m && m.source === "directory" && m.path && real(m.path) === real(process.argv[1]);
    console.log(!m ? "missing" : ours ? "ours" : "other");' "$market" || echo error
}
pstate="$(plugin_state)"
initial="$pstate"  # enabled here means it may already be loaded in this session
[ "$pstate" = error ] && echo "[session-start] could not read the plugin list; skipped install" >&2
if [ "$pstate" = missing ]; then
  mstate="$(market_state)"
  if [ "$mstate" = missing ]; then
    claude plugin marketplace add "$market" >/dev/null 2>&1 || true
    mstate="$(market_state)"
  fi
  if [ "$mstate" = other ]; then
    echo "[session-start] local-slack is registered from another source; left it alone and skipped install" >&2
  elif [ "$mstate" != ours ]; then
    echo "[session-start] could not register the local-slack marketplace" >&2
  elif claude plugin install "$plugin" --scope user >/dev/null 2>&1; then
    echo "[session-start] installed $plugin" >&2
  else
    echo "[session-start] could not install $plugin" >&2
  fi
fi

# 2b. Keep the plugin disabled unless SLACK_CLOUD_PLUGIN=enabled.
#     Channels can't run in a cloud session, yet an enabled copy still opens
#     a Socket Mode connection and Slack spreads events across every open
#     connection, so it would take messages meant for a real bridge.
#     This sets the saved state; a plugin already loaded in a resumed
#     session stays loaded until the session restarts. In a fresh container
#     the plugin is installed by this hook, after plugins load, so it isn't
#     running yet. If it can't be disabled it is uninstalled, and if that
#     fails too the hook exits non-zero.
pstate="$(plugin_state)"
if [ "${SLACK_CLOUD_PLUGIN:-disabled}" = "enabled" ]; then
  if [ "$pstate" = disabled ]; then
    if [ "$(market_state)" != ours ]; then
      echo "[session-start] $plugin does not come from this checkout; not enabled" >&2
    elif ! claude plugin enable "$plugin" >/dev/null 2>&1; then
      echo "[session-start] could not enable $plugin" >&2
    fi
  fi
elif [ "$pstate" != missing ] && [ "$pstate" != disabled ]; then
  # enabled, or unknown because the listing failed: disable, then require a
  # confirmed disabled/missing state; otherwise uninstall and confirm missing.
  claude plugin disable "$plugin" >/dev/null 2>&1 || true
  pstate="$(plugin_state)"
  if [ "$pstate" != disabled ] && [ "$pstate" != missing ]; then
    claude plugin uninstall "$plugin" >/dev/null 2>&1 || true
    if [ "$(plugin_state)" = missing ]; then
      echo "[session-start] could not confirm $plugin is disabled; uninstalled it instead" >&2
    else
      echo "[session-start] could not confirm $plugin is disabled or removed; it may take Slack events" >&2
      exit 1
    fi
  fi
  if [ "$initial" = enabled ]; then
    echo "[session-start] $plugin was enabled when this session started; restart the session to stop its Slack connection"
  fi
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
// If that fails, say so and write nothing: the tokens would not be private.
for (const [p, mode] of [[dir, 0o700], [file, 0o600]]) {
  if (!fs.existsSync(p)) continue;
  try { fs.chmodSync(p, mode); } catch (e) {
    log(`could not chmod ${p} to ${mode.toString(8)} (${e.code}); tokens may be readable by others, nothing written`);
    process.exit(1);
  }
}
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
  if (!v.startsWith(prefix) || /[\r\n]/.test(v)) { log(`${key} must be a single-line ${prefix} token; not filled`); continue; }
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
