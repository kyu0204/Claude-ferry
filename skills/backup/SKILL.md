---
name: backup
description: Set the backup folder (e.g. Google Drive), back up sessions now, or check backup status.
---

# claude-ferry: backup

The script is `${CLAUDE_PLUGIN_ROOT}/scripts/vault.ps1`. If that variable is not substituted, find `vault.ps1` under `~/.claude/plugins` (path containing `claude-ferry`). Run it with PowerShell:
`powershell -NoProfile -ExecutionPolicy Bypass -File <vault.ps1> <command> ...`

After setup, every session is backed up automatically when it ends (SessionEnd hook). To save the running session earlier, the user sends exactly `ferry save` in the chat: a hook saves it and pushes the linked repository (committed work only), without the message reaching the model. Suggest that instead of running a backup command for the current session. For other sessions: `save -Id <prefix>` or `save -All` (all linked sessions). A copy never overwrites a vault copy that has turns this PC lacks (the conversation went on at another PC); such sessions are reported and updated with `sync`.

## Steps

1. Show the current setting: `config`.
2. If no vault is set, or the user wants to change it, ask which folder to use (suggest a folder inside their Google Drive synced folder, e.g. `G:\My Drive\claude-sessions`). Then run `config -VaultDir "<folder>"`.
3. To back up now: `backup -All` (every local session) or `backup -Id <prefix>` (chosen ones). Report the counts, and relay the lines about sessions newer in the vault (offer `sync -Id <id>`) or changed on both sides (ask which copy to keep, then `sync -Id <id> -Prefer local|vault`).

Vault layout: `<vault>\projects\<project-folder>\<session-id>.jsonl` (+ the session's side folder and the project's `memory\`), `<vault>\heads\<id>.json` (line count and last line of the vault copy, used to compare copies), `<vault>\links\` (linked sessions), `<vault>\conflicts\` (copies set aside when both PCs changed a session), and `<vault>\titles.json` with the desktop app's session titles.

Never put the vault in a shared folder: transcripts can hold secrets the user pasted.
