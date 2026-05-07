#!/usr/bin/env bash
# Telegram remote-approver for Claude Code (macOS).
#
# What this does:
#   - Installs a PreToolUse hook that routes approval prompts for sensitive tools
#     (Bash, Write, Edit, MultiEdit, NotebookEdit, WebFetch, WebSearch, mcp__*)
#     to a Telegram bot you control. Tap Allow/Deny on your phone.
#   - Read-only tools (Read, Glob, Grep, LS, TodoWrite, NotebookRead) auto-allow
#     without notifying you.
#   - 60s timeout — if you don't respond, falls back to the normal CLI prompt.
#
# Prereqs:
#   - macOS with Claude Code installed
#   - Node.js >= 18 on PATH (`node --version` to check)
#   - A Telegram account on your phone
#
# Run:   bash tg-claude-approver-install.sh
#
set -euo pipefail

ROOT="$HOME/.claude/remote-approver"
HOOK_DIR="$HOME/.claude/hooks"
PLIST="$HOME/Library/LaunchAgents/com.claude.tg-approver.plist"
SETTINGS="$HOME/.claude/settings.json"
LABEL="com.claude.tg-approver"

NODE_BIN="$(command -v node || true)"
if [ -z "$NODE_BIN" ]; then
  echo "❌ node not found on PATH. Install Node.js 18+ and retry." >&2
  exit 1
fi

mkdir -p "$ROOT" "$HOOK_DIR" "$HOME/Library/LaunchAgents"

echo "📝 Writing daemon, hook, and setup scripts to $ROOT and $HOOK_DIR ..."

# -------------------------- daemon.mjs --------------------------
cat > "$ROOT/daemon.mjs" <<'DAEMON_EOF'
#!/usr/bin/env node
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import https from 'node:https';
import { randomBytes } from 'node:crypto';

const CONFIG_PATH = path.join(os.homedir(), '.claude/remote-approver/config.json');
const SOCKET_PATH = path.join(os.homedir(), '.claude/remote-approver/daemon.sock');
const LOG_PATH = path.join(os.homedir(), '.claude/remote-approver/daemon.log');

function log(...args) {
  const line = `[${new Date().toISOString()}] ${args.map(a => typeof a === 'string' ? a : JSON.stringify(a)).join(' ')}\n`;
  fs.appendFileSync(LOG_PATH, line);
}

const cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
const { bot_token, chat_id } = cfg;
if (!bot_token || !chat_id) { log('FATAL: bot_token or chat_id missing'); process.exit(1); }

const pending = new Map();

function tg(method, body) {
  return new Promise((resolve, reject) => {
    const data = JSON.stringify(body);
    const req = https.request({
      method: 'POST',
      hostname: 'api.telegram.org',
      path: `/bot${bot_token}/${method}`,
      headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(data) },
      timeout: 65_000,
    }, res => {
      let chunks = '';
      res.on('data', c => chunks += c);
      res.on('end', () => {
        try { const p = JSON.parse(chunks); p.ok ? resolve(p.result) : reject(new Error(`telegram ${method}: ${p.description}`)); }
        catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('telegram timeout')));
    req.write(data); req.end();
  });
}

function fmtToolInput(toolName, input) {
  try {
    if (toolName === 'Bash' && input?.command) {
      const cmd = String(input.command);
      return '```\n' + (cmd.length > 1500 ? cmd.slice(0, 1500) + '\n…(truncated)' : cmd) + '\n```';
    }
    if (['Write','Edit','MultiEdit','NotebookEdit'].includes(toolName)) {
      return '`' + (input?.file_path || input?.notebook_path || '?') + '`';
    }
    if (['WebFetch','WebSearch'].includes(toolName)) {
      return '`' + (input?.url || input?.query || '?') + '`';
    }
    const j = JSON.stringify(input || {}, null, 2);
    return '```\n' + (j.length > 1500 ? j.slice(0, 1500) + '\n…(truncated)' : j) + '\n```';
  } catch { return '_(unprintable)_'; }
}

const escapeMd = s => String(s).replace(/[_*[\]()~`>#+=|{}.!\\-]/g, '\\$&');

async function ask(req) {
  const id = randomBytes(6).toString('hex');
  const timeoutMs = (cfg.timeout_seconds || 60) * 1000;
  const cwdShort = (req.cwd || '').replace(os.homedir(), '~');
  const text =
    `🤖 *Claude wants to use* \`${escapeMd(req.tool_name)}\`\n` +
    `📁 ${escapeMd(cwdShort)}\n\n` +
    fmtToolInput(req.tool_name, req.tool_input);

  let message_id;
  try {
    const sent = await tg('sendMessage', {
      chat_id, text, parse_mode: 'MarkdownV2',
      reply_markup: { inline_keyboard: [[
        { text: '✅ Allow',  callback_data: `a:${id}` },
        { text: '❌ Deny',   callback_data: `d:${id}` },
        { text: '⏭ Ask CLI', callback_data: `s:${id}` },
      ]] },
    });
    message_id = sent.message_id;
  } catch (e) { log('sendMessage failed:', e.message); return { decision: 'ask', reason: 'telegram_send_failed' }; }

  return await new Promise(resolve => {
    const timer = setTimeout(() => {
      pending.delete(id);
      tg('editMessageText', { chat_id, message_id, text: text + '\n\n⏱ _Timed out_', parse_mode: 'MarkdownV2' }).catch(()=>{});
      resolve({ decision: 'ask', reason: 'timeout' });
    }, timeoutMs);
    pending.set(id, { resolve, message_id, timer, text });
  });
}

let lastUpdateId = 0;
async function pollLoop() {
  while (true) {
    try {
      const updates = await tg('getUpdates', { offset: lastUpdateId + 1, timeout: 50, allowed_updates: ['callback_query'] });
      for (const u of updates) {
        lastUpdateId = u.update_id;
        const cq = u.callback_query;
        if (!cq) continue;
        if (String(cq.from.id) !== String(chat_id)) {
          log('rejected callback from wrong user:', cq.from.id);
          await tg('answerCallbackQuery', { callback_query_id: cq.id, text: 'Not authorized' }).catch(()=>{});
          continue;
        }
        const [action, id] = (cq.data || '').split(':');
        const p = pending.get(id);
        if (!p) {
          await tg('answerCallbackQuery', { callback_query_id: cq.id, text: 'Request expired' }).catch(()=>{});
          continue;
        }
        clearTimeout(p.timer); pending.delete(id);
        const decision = action === 'a' ? 'allow' : action === 'd' ? 'deny' : 'ask';
        const label = action === 'a' ? '✅ Allowed' : action === 'd' ? '❌ Denied' : '⏭ Sent to CLI';
        await tg('answerCallbackQuery', { callback_query_id: cq.id, text: label }).catch(()=>{});
        await tg('editMessageText', { chat_id, message_id: p.message_id, text: p.text + `\n\n${label}`, parse_mode: 'MarkdownV2' }).catch(()=>{});
        p.resolve({ decision, reason: 'user' });
      }
    } catch (e) { log('poll error:', e.message); await new Promise(r => setTimeout(r, 5_000)); }
  }
}

try { fs.unlinkSync(SOCKET_PATH); } catch {}
const server = net.createServer(conn => {
  let buf = '';
  conn.on('data', chunk => {
    buf += chunk;
    const nl = buf.indexOf('\n');
    if (nl === -1) return;
    const line = buf.slice(0, nl); buf = buf.slice(nl + 1);
    let req;
    try { req = JSON.parse(line); } catch { conn.end(JSON.stringify({decision:'ask',reason:'bad_request'})+'\n'); return; }
    ask(req).then(r => { try { conn.end(JSON.stringify(r)+'\n'); } catch {} })
            .catch(e => { log('ask error:', e.message); try { conn.end(JSON.stringify({decision:'ask',reason:'daemon_error'})+'\n'); } catch {} });
  });
  conn.on('error', e => log('conn error:', e.message));
});
server.listen(SOCKET_PATH, () => {
  fs.chmodSync(SOCKET_PATH, 0o600);
  log('daemon listening on', SOCKET_PATH);
  pollLoop().catch(e => { log('FATAL pollLoop:', e.message); process.exit(1); });
});

process.on('SIGTERM', () => { try { fs.unlinkSync(SOCKET_PATH); } catch {} process.exit(0); });
process.on('SIGINT',  () => { try { fs.unlinkSync(SOCKET_PATH); } catch {} process.exit(0); });
DAEMON_EOF

# -------------------------- hook --------------------------
cat > "$HOOK_DIR/tg-approve.mjs" <<'HOOK_EOF'
#!/usr/bin/env node
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const SOCKET_PATH = path.join(os.homedir(), '.claude/remote-approver/daemon.sock');
const AUTO_ALLOW = new Set(['Read','Glob','Grep','LS','TodoWrite','NotebookRead']);

function emit(decision, reason) {
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      permissionDecision: decision,
      ...(reason ? { permissionDecisionReason: reason } : {}),
    },
  }));
  process.exit(0);
}

async function readStdin() {
  return new Promise(resolve => {
    let buf = ''; process.stdin.on('data', c => buf += c); process.stdin.on('end', () => resolve(buf));
  });
}

(async () => {
  const raw = await readStdin();
  let req; try { req = JSON.parse(raw); } catch { emit('ask'); }
  const tool = req?.tool_name || '';
  if (AUTO_ALLOW.has(tool)) emit('allow', 'auto-allow safe tool');
  if (!fs.existsSync(SOCKET_PATH)) emit('ask', 'daemon not running');

  const conn = net.createConnection(SOCKET_PATH);
  let buf = '', done = false;
  const timer = setTimeout(() => { if (!done) { done = true; conn.destroy(); emit('ask', 'daemon timeout'); } }, 75_000);
  conn.on('connect', () => {
    conn.write(JSON.stringify({ tool_name: tool, tool_input: req.tool_input, cwd: req.cwd, session_id: req.session_id }) + '\n');
  });
  conn.on('data', c => buf += c);
  conn.on('end', () => {
    if (done) return; done = true; clearTimeout(timer);
    try {
      const resp = JSON.parse(buf.trim() || '{}');
      const d = resp.decision || 'ask';
      emit(d === 'allow' ? 'allow' : d === 'deny' ? 'deny' : 'ask', resp.reason);
    } catch { emit('ask', 'bad daemon response'); }
  });
  conn.on('error', () => { if (done) return; done = true; clearTimeout(timer); emit('ask', 'daemon unreachable'); });
})();
HOOK_EOF

chmod +x "$ROOT/daemon.mjs" "$HOOK_DIR/tg-approve.mjs"

# -------------------------- interactive setup --------------------------
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📲 Step 1: Create your Telegram bot"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  1. Open Telegram, search for @BotFather, start a chat"
echo "  2. Send: /newbot"
echo "  3. Pick a name (e.g., 'Divyansh Claude Approver')"
echo "  4. Pick a username ending in 'bot' (e.g., divyansh_claude_approver_bot)"
echo "  5. BotFather will give you a token like 123456:ABC-xyz..."
echo ""
read -r -p "Paste your bot token here: " TOKEN
TOKEN="$(echo "$TOKEN" | tr -d '[:space:]')"

# Verify bot
ME=$(curl -s "https://api.telegram.org/bot${TOKEN}/getMe")
if ! echo "$ME" | grep -q '"ok":true'; then
  echo "❌ Bot token rejected by Telegram. Response: $ME" >&2
  exit 1
fi
USERNAME=$(echo "$ME" | sed -E 's/.*"username":"([^"]+)".*/\1/')
echo "✓ Bot verified: @$USERNAME"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📲 Step 2: Send a message to your bot"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Open: https://t.me/$USERNAME"
echo "  Hit Start (or send any message like 'hi')"
echo ""
read -r -p "Press Enter once you've messaged the bot..." _

UPDATES=$(curl -s "https://api.telegram.org/bot${TOKEN}/getUpdates")
CHAT_ID=$(echo "$UPDATES" | python3 -c "
import sys, json
d = json.load(sys.stdin).get('result', [])
for u in d:
    m = u.get('message') or u.get('edited_message') or {}
    f = m.get('from') or {}
    if f and not f.get('is_bot'):
        print(f.get('id')); break
" 2>/dev/null)

if [ -z "$CHAT_ID" ]; then
  echo "❌ Couldn't find your chat ID. Did you send a message to @$USERNAME? Try again." >&2
  exit 1
fi
echo "✓ Chat ID: $CHAT_ID"

# Write config
cat > "$ROOT/config.json" <<JSON
{
  "bot_token": "$TOKEN",
  "chat_id": $CHAT_ID,
  "timeout_seconds": 60
}
JSON
chmod 600 "$ROOT/config.json"
echo "✓ Wrote $ROOT/config.json (chmod 600)"

# launchd plist
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$NODE_BIN</string>
    <string>$ROOT/daemon.mjs</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$ROOT/daemon.out.log</string>
  <key>StandardErrorPath</key><string>$ROOT/daemon.err.log</string>
</dict>
</plist>
PLIST_EOF

launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
sleep 1
if launchctl list | grep -q "$LABEL"; then
  echo "✓ Daemon loaded ($LABEL)"
else
  echo "⚠ launchctl load may have failed — check $ROOT/daemon.err.log"
fi

# Patch settings.json
if [ -f "$SETTINGS" ]; then
  cp "$SETTINGS" "${SETTINGS}.bak.$(date +%s)"
fi

python3 - "$SETTINGS" "$NODE_BIN" "$HOOK_DIR/tg-approve.mjs" <<'PY'
import json, sys, os
settings_path, node_bin, hook_path = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(settings_path) as f: s = json.load(f)
except (FileNotFoundError, json.JSONDecodeError): s = {}
s.setdefault('hooks', {}).setdefault('PreToolUse', [])
s['hooks']['PreToolUse'] = [
    h for h in s['hooks']['PreToolUse']
    if not any('tg-approve.mjs' in (x.get('command') or '') for x in (h.get('hooks') or []))
]
s['hooks']['PreToolUse'].append({
    'matcher': 'Bash|Write|Edit|MultiEdit|NotebookEdit|WebFetch|WebSearch|mcp__.*',
    'hooks': [{'type': 'command', 'command': f'{node_bin} {hook_path}'}],
})
with open(settings_path, 'w') as f: json.dump(s, f, indent=2)
print(f'✓ Patched {settings_path}')
PY

# Hello message
curl -s -X POST "https://api.telegram.org/bot${TOKEN}/sendMessage" \
  -H 'Content-Type: application/json' \
  -d "{\"chat_id\":$CHAT_ID,\"text\":\"✅ Claude Approver is set up. You'll get approval requests here.\"}" > /dev/null

echo ""
echo "🎉 Done!"
echo ""
echo "Open a NEW Claude Code session and ask Claude to run a bash command."
echo "You'll get a Telegram notification with Allow/Deny/Ask CLI buttons."
echo ""
echo "Useful commands:"
echo "  Tail log:     tail -f $ROOT/daemon.log"
echo "  Restart:      launchctl kickstart -k gui/\$(id -u)/$LABEL"
echo "  Disable:      launchctl unload $PLIST"
echo "  Re-enable:    launchctl load $PLIST"
