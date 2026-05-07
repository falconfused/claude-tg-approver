#!/usr/bin/env node
// PreToolUse hook: ask the local Telegram-approver daemon whether to allow this tool call.
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const SOCKET_PATH = path.join(os.homedir(), '.claude/remote-approver/daemon.sock');

const AUTO_ALLOW = new Set(['Read', 'Glob', 'Grep', 'LS', 'TodoWrite', 'NotebookRead']);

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
    let buf = '';
    process.stdin.on('data', c => buf += c);
    process.stdin.on('end',  () => resolve(buf));
  });
}

const TIMEOUT_MS = 75_000; // > daemon's 60s default so daemon's timeout fires first

(async () => {
  const raw = await readStdin();
  let req;
  try { req = JSON.parse(raw); } catch { emit('ask'); }

  const tool = req?.tool_name || '';
  if (AUTO_ALLOW.has(tool)) emit('allow', 'auto-allow safe tool');

  // Talk to daemon over Unix socket. If unreachable, fall back to normal CLI prompt.
  if (!fs.existsSync(SOCKET_PATH)) emit('ask', 'daemon not running');

  const conn = net.createConnection(SOCKET_PATH);
  let buf = '';
  let done = false;
  const timer = setTimeout(() => {
    if (!done) { done = true; conn.destroy(); emit('ask', 'daemon timeout'); }
  }, TIMEOUT_MS);

  conn.on('connect', () => {
    conn.write(JSON.stringify({
      tool_name: tool,
      tool_input: req.tool_input,
      cwd: req.cwd,
      session_id: req.session_id,
    }) + '\n');
  });
  conn.on('data', chunk => { buf += chunk; });
  conn.on('end', () => {
    if (done) return; done = true; clearTimeout(timer);
    try {
      const resp = JSON.parse(buf.trim() || '{}');
      const d = resp.decision || 'ask';
      emit(d === 'allow' ? 'allow' : d === 'deny' ? 'deny' : 'ask', resp.reason);
    } catch { emit('ask', 'bad daemon response'); }
  });
  conn.on('error', () => {
    if (done) return; done = true; clearTimeout(timer);
    emit('ask', 'daemon unreachable');
  });
})();
