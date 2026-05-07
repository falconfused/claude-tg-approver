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
if (!bot_token || !chat_id) {
  log('FATAL: bot_token or chat_id missing in config');
  process.exit(1);
}

const pending = new Map(); // request_id -> { resolve, message_id, timer }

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
        try {
          const parsed = JSON.parse(chunks);
          if (!parsed.ok) reject(new Error(`telegram ${method}: ${parsed.description}`));
          else resolve(parsed.result);
        } catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
    req.on('timeout', () => { req.destroy(new Error('telegram timeout')); });
    req.write(data);
    req.end();
  });
}

function fmtToolInput(toolName, input) {
  try {
    if (toolName === 'Bash' && input?.command) {
      const cmd = String(input.command);
      return '```\n' + (cmd.length > 1500 ? cmd.slice(0, 1500) + '\n…(truncated)' : cmd) + '\n```';
    }
    if (toolName === 'Write' || toolName === 'Edit' || toolName === 'MultiEdit' || toolName === 'NotebookEdit') {
      return '`' + (input?.file_path || input?.notebook_path || '?') + '`';
    }
    if (toolName === 'WebFetch' || toolName === 'WebSearch') {
      return '`' + (input?.url || input?.query || '?') + '`';
    }
    const j = JSON.stringify(input || {}, null, 2);
    return '```\n' + (j.length > 1500 ? j.slice(0, 1500) + '\n…(truncated)' : j) + '\n```';
  } catch { return '_(unprintable)_'; }
}

function escapeMd(s) {
  return String(s).replace(/[_*[\]()~`>#+=|{}.!\\-]/g, '\\$&');
}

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
      chat_id,
      text,
      parse_mode: 'MarkdownV2',
      reply_markup: {
        inline_keyboard: [[
          { text: '✅ Allow',  callback_data: `a:${id}` },
          { text: '❌ Deny',   callback_data: `d:${id}` },
          { text: '⏭ Ask CLI', callback_data: `s:${id}` },
        ]],
      },
    });
    message_id = sent.message_id;
  } catch (e) {
    log('sendMessage failed:', e.message);
    return { decision: 'ask', reason: 'telegram_send_failed' };
  }

  return await new Promise(resolve => {
    const timer = setTimeout(() => {
      pending.delete(id);
      tg('editMessageText', {
        chat_id, message_id,
        text: text + '\n\n⏱ _Timed out — fell back to CLI prompt_',
        parse_mode: 'MarkdownV2',
      }).catch(() => {});
      resolve({ decision: 'ask', reason: 'timeout' });
    }, timeoutMs);
    pending.set(id, { resolve, message_id, timer, text });
  });
}

// Long-poll Telegram for callback_query events.
let lastUpdateId = 0;
async function pollLoop() {
  while (true) {
    try {
      const updates = await tg('getUpdates', {
        offset: lastUpdateId + 1,
        timeout: 50,
        allowed_updates: ['callback_query'],
      });
      for (const u of updates) {
        lastUpdateId = u.update_id;
        const cq = u.callback_query;
        if (!cq) continue;
        if (String(cq.from.id) !== String(chat_id)) {
          log('rejected callback from wrong user:', cq.from.id);
          await tg('answerCallbackQuery', { callback_query_id: cq.id, text: 'Not authorized' }).catch(() => {});
          continue;
        }
        const [action, id] = (cq.data || '').split(':');
        const p = pending.get(id);
        if (!p) {
          await tg('answerCallbackQuery', { callback_query_id: cq.id, text: 'Request expired' }).catch(() => {});
          continue;
        }
        clearTimeout(p.timer);
        pending.delete(id);
        const decision = action === 'a' ? 'allow' : action === 'd' ? 'deny' : 'ask';
        const label = action === 'a' ? '✅ Allowed' : action === 'd' ? '❌ Denied' : '⏭ Sent to CLI';
        await tg('answerCallbackQuery', { callback_query_id: cq.id, text: label }).catch(() => {});
        await tg('editMessageText', {
          chat_id, message_id: p.message_id,
          text: p.text + `\n\n${label}`,
          parse_mode: 'MarkdownV2',
        }).catch(() => {});
        p.resolve({ decision, reason: 'user' });
      }
    } catch (e) {
      log('poll error:', e.message);
      await new Promise(r => setTimeout(r, 5_000));
    }
  }
}

// Unix socket server: hook sends one JSON line, gets one JSON line back.
try { fs.unlinkSync(SOCKET_PATH); } catch {}
const server = net.createServer(conn => {
  let buf = '';
  conn.on('data', chunk => {
    buf += chunk;
    const nl = buf.indexOf('\n');
    if (nl === -1) return;
    const line = buf.slice(0, nl);
    buf = buf.slice(nl + 1);
    let req;
    try { req = JSON.parse(line); }
    catch { conn.end(JSON.stringify({ decision: 'ask', reason: 'bad_request' }) + '\n'); return; }
    ask(req).then(result => {
      try { conn.end(JSON.stringify(result) + '\n'); } catch {}
    }).catch(err => {
      log('ask error:', err.message);
      try { conn.end(JSON.stringify({ decision: 'ask', reason: 'daemon_error' }) + '\n'); } catch {}
    });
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
