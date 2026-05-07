# claude-tg-approver

Approve Claude Code's tool calls from your phone via a Telegram bot.

When [Claude Code](https://www.claude.com/product/claude-code) wants to run a sensitive tool (`Bash`, `Write`, `Edit`, `WebFetch`, MCP tools, etc.) you get a Telegram push notification with **✅ Allow** / **❌ Deny** / **⏭ Ask CLI** buttons. Tap from your lock screen — no need to be at the laptop. Read-only tools (`Read`, `Glob`, `Grep`, `LS`, etc.) auto-allow without notifying you. If you don't respond in 60 seconds, it falls back to the normal terminal prompt.

Built as a [`PreToolUse` hook](https://code.claude.com/docs/en/hooks) — no plugin, no fork of Claude Code, no third-party servers besides Telegram itself.

## Why

Claude Code's official mobile app pushes notifications when Claude needs you, but doesn't let you approve from the phone — you still have to walk back to your laptop. This fixes that.

## Architecture

```
┌──────────────────┐    Unix socket    ┌────────────┐    HTTPS   ┌──────────┐
│ Claude Code hook │ ─────────────────►│   daemon   │◄──────────►│ Telegram │
│ (PreToolUse)     │ ◄─ allow/deny/ask │ (launchd)  │ long-poll  │   Bot    │
└──────────────────┘                   └────────────┘            └────┬─────┘
                                                                      │ push
                                                                      ▼
                                                               ┌──────────────┐
                                                               │ Your phone   │
                                                               │ (Allow/Deny) │
                                                               └──────────────┘
```

- **Daemon** ([`src/daemon.mjs`](src/daemon.mjs)) — long-polls Telegram for button taps, listens on a Unix socket. Runs under `launchd`, auto-starts at login.
- **Hook** ([`src/hook.mjs`](src/hook.mjs)) — invoked by Claude Code on every tool call, talks to the daemon over the socket, prints `permissionDecision` JSON.
- **Installer** ([`install.sh`](install.sh)) — bundles both scripts as heredocs so end users can install with a single command.

## Requirements

- macOS (uses `launchd`; Linux port would need a `systemd` user service instead)
- Node.js ≥ 18 (no npm dependencies)
- Claude Code installed
- Telegram on your phone

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/falconfused/claude-tg-approver/main/install.sh -o install.sh
bash install.sh
```

The installer:
1. Walks you through creating your own Telegram bot via [@BotFather](https://t.me/botfather)
2. Fetches your chat ID after you message the bot
3. Writes config (`~/.claude/remote-approver/config.json`, `chmod 600`)
4. Installs and loads the launchd `LaunchAgent`
5. Patches `~/.claude/settings.json` to register the hook (with timestamped backup)
6. Sends a "✅ Set up" hello message to confirm

After install, open a new Claude Code session and ask Claude to run `ls`. Your phone should buzz.

## What gets installed

| Path | Purpose |
| --- | --- |
| `~/.claude/remote-approver/daemon.mjs` | The long-running daemon |
| `~/.claude/remote-approver/config.json` | Bot token + chat_id (`chmod 600`) |
| `~/.claude/remote-approver/daemon.log` | Daemon's own log (rotates manually for now) |
| `~/.claude/hooks/tg-approve.mjs` | The PreToolUse hook |
| `~/Library/LaunchAgents/com.claude.tg-approver.plist` | Auto-starts daemon at login |
| `~/.claude/settings.json` | Patched with the hook entry (backup at `*.bak.<ts>`) |

## Configuration

`~/.claude/remote-approver/config.json`:

```json
{
  "bot_token": "123456:ABC-...",
  "chat_id": 123456789,
  "timeout_seconds": 60
}
```

After editing, restart the daemon: `launchctl kickstart -k gui/$(id -u)/com.claude.tg-approver`.

To change which tools are intercepted, edit the `matcher` regex in `~/.claude/settings.json` (under `hooks.PreToolUse[*].matcher`). Default:

```
Bash|Write|Edit|MultiEdit|NotebookEdit|WebFetch|WebSearch|mcp__.*
```

To change which tools auto-allow without notifying, edit `AUTO_ALLOW` in `~/.claude/hooks/tg-approve.mjs`.

## Useful commands

```bash
# Tail daemon log
tail -f ~/.claude/remote-approver/daemon.log

# Restart daemon (after config edit)
launchctl kickstart -k gui/$(id -u)/com.claude.tg-approver

# Disable temporarily
launchctl unload ~/Library/LaunchAgents/com.claude.tg-approver.plist

# Re-enable
launchctl load ~/Library/LaunchAgents/com.claude.tg-approver.plist

# Uninstall (manual)
launchctl unload ~/Library/LaunchAgents/com.claude.tg-approver.plist
rm ~/Library/LaunchAgents/com.claude.tg-approver.plist
rm -rf ~/.claude/remote-approver ~/.claude/hooks/tg-approve.mjs
# Then edit ~/.claude/settings.json and remove the hook entry under hooks.PreToolUse
```

## Security & privacy

**Read this before using for anything sensitive.**

- **Telegram cloud chats are not end-to-end encrypted.** Approval messages contain the actual `bash` command or file path being approved. Telegram operators can read these. Use this for personal-dev work, not for highly confidential commands. (For an upgrade path, see [Roadmap](#roadmap).)
- **The bot token is full access.** Anyone holding the token can read all chats with the bot and impersonate it. The installer chmods the config to `0600`. If the token ever leaks, **revoke immediately** in [@BotFather](https://t.me/botfather) → `/revoke`.
- **Only your Telegram user ID can approve.** The daemon validates `callback_query.from.id` against the configured `chat_id` — even if someone added the bot to a group, only your taps are honored.
- **Fail-open to you, fail-closed to remote attackers.** If the daemon is down or unreachable, the hook returns `ask`, falling back to the standard CLI prompt at your terminal. A network attacker can't silently approve.
- **The hook never grants more than the user grants.** Approving in Telegram returns `permissionDecision: "allow"` for that one tool call only — no global allowlist, no persistence between calls.

## Roadmap

- [ ] **Opaque-token mode** — send only a request ID via Telegram, have the Approve button call a local URL (over Tailscale or Cloudflare Tunnel) to fetch the real command. Keeps payloads off Telegram entirely.
- [ ] **Linux support** — port the launchd plist to a systemd user service.
- [ ] **Tool-summary mode** — show a one-line summary instead of the full command, for sensitive contexts.
- [ ] **Allowlist persistence** — "Always allow `git status`" → save to settings.json so future calls skip the prompt.
- [ ] **Per-tool timeouts** — quick auto-deny for high-risk tools, longer wait for benign ones.

## Why not Slack? Why not ntfy?

Both were considered:

- **Slack Socket Mode** — works great if you're a workspace admin. If you're not (and most engineers aren't), installing a custom Slack app needs IT approval. Killed for "deploy in 30 minutes" use cases.
- **ntfy.sh public** — no per-topic auth, no E2EE, action-button POSTs are forgeable by anyone who learns the topic URL. Acceptable for non-sensitive notifications, **not** acceptable as a control plane that approves arbitrary bash on a corporate dev machine.
- **Self-hosted ntfy with HMAC-signed action URLs** — solid choice, but requires running a server. Telegram bot is simpler for individual devs.

## License

[MIT](LICENSE) © 2026 Vivek Goswami

## Contributing

Issues and PRs welcome. The codebase is intentionally tiny (~250 lines total, no dependencies) — keep it that way.
