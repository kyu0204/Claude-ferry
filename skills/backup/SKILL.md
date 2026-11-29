---
name: backup
description: Set up or run session-vault backups of Claude Code sessions to a vault folder such as a Google Drive synced folder. Use when the user wants to set the backup folder, back up sessions now, or check backup status.
---

# session-vault: backup

The script is `${CLAUDE_PLUGIN_ROOT}/scripts/vault.ps1`. If that variable is not substituted, find `vault.ps1` under `~/.claude/plugins` (path containing `session-vault`). Run it with PowerShell:
`powershell -NoProfile -ExecutionPolicy Bypass -File <vault.ps1> <command> ...`

After setup, every session is backed up automatically: a Stop hook copies the running session at most every 5 minutes, and a SessionEnd hook copies it when it ends. A copy never overwrites a vault copy that has turns this PC lacks (the conversation went on at another PC); such sessions are reported and updated with `sync`.

## Steps

1. Show the current setting: `config`.
2. If no vault is set, or the user wants to change it, ask which folder to use (suggest a folder inside their Google Drive synced folder, e.g. `G:\My Drive\claude-sessions`). Then run `config -VaultDir "<folder>"`.
3. To back up now: `backup -All` (every local session) or `backup -Id <prefix>` (chosen ones). Report the counts, and relay the lines about sessions newer in the vault (offer `sync -Id <id>`) or changed on both sides (ask which copy to keep, then `sync -Id <id> -Prefer local|vault`).

Vault layout: `<vault>\projects\<project-folder>\<session-id>.jsonl` (+ the session's side folder and the project's `memory\`), `<vault>\heads\<id>.json` (line count and last line of the vault copy, used to compare copies), `<vault>\links\` (linked sessions), `<vault>\conflicts\` (copies set aside when both PCs changed a session), and `<vault>\titles.json` with the desktop app's session titles.

Never put the vault in a shared folder: transcripts can hold secrets the user pasted.
