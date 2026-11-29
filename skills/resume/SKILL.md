---
name: resume
description: Restore a backed-up Claude Code session onto this PC (re-linking it to a project folder whose path may differ from the original PC) and open it with claude --resume in a new terminal. Use when the user wants to continue an old or backed-up session as the original session.
---

# session-vault: resume

The script is `${CLAUDE_PLUGIN_ROOT}/scripts/vault.ps1`. If that variable is not substituted, find `vault.ps1` under `~/.claude/plugins` (path containing `session-vault`). Run it with PowerShell:
`powershell -NoProfile -ExecutionPolicy Bypass -File <vault.ps1> <command> ...`

`-Source` is `vault` (default, the configured vault), `local` (this PC's `~/.claude`), or a folder path (e.g. files the user downloaded from Drive).

## Steps

1. Find the session. If it is already on this PC, `list -Source local -Filter <text>`; otherwise `list` (vault) or `list -Source "<download folder>"`. Show the user the matching rows (id, date, title, original project path) and let them pick. Use `-Filter` with words from the user's description to narrow it.
2. For a linked session (`links` lists it), `sync -Id <prefix>` does this step: it restores the session when only the vault has it (finding the clone by its GitHub remote; pass `-ProjectPath` if it is not found), updates this PC's copy when the conversation went on at another PC, or copies this PC's newer turns to the vault. Statuses: `same`, `pulled`, `pushed`, `active` (this PC's copy was written in the last 2 minutes; ask the user to close that window, then rerun), `diverged` (both PCs added turns: ask which to keep, then `-Prefer local|vault`; the other copy goes to `conflicts\`), `missing-clone` (clone the repository first). `open` runs the same sync first.
   For any other session not on this PC yet, restore it:
   - Ask where the project lives on this PC when the original path does not exist here (check with Test-Path). Folder names and layout may differ from the old PC.
   - One project: `restore -Source <src> -Id <prefix> -ProjectPath "<folder on this PC>"`
   - Many projects under a moved parent: `restore -Source <src> -Id <a>,<b> -PathMap @{ '<old parent>' = '<new parent>' }`
   - Add `-WithMemory` when the user wants the project's memory files too. Add `-Force` only if the user agrees to overwrite a session already restored.
   - The project folder itself must exist (clone or copy the code) before resuming; the script warns if it does not.
3. If the session is linked (`links` lists it), check the clone first: `check -Id <prefix>` (add `-ProjectPath "<folder>"` if the session is not restored yet). It fetches and prints a status:
   - `same` or `ahead`: fine to continue.
   - `behind`: ask the user, then `check -Id <prefix> -Pull` (fast-forward only; refuses with local changes or on another branch).
   - `not-pushed`: the last commit was never pushed from the original PC; it has to be pushed there first.
   - `diverged`, `missing`, `not-a-repo`: tell the user what the notes say; do not fix it without asking.
   Also relay notes about uncommitted work left on the original PC, since GitHub does not have it.
4. Open it: `open -Id <prefix>` starts a new PowerShell window in the project folder running `claude --resume <id>`. Add `-Fork` when the user wants a new branch of the conversation and to leave the original untouched. Use `-PrintOnly` to just show the command. For a linked session `open` runs the check itself and refuses unless the status is `same` or `ahead`; pass `-Force` only if the user wants to open it anyway.
5. Tell the user the window opened (or give the printed command). Note that a session restored this way opens in the CLI; the desktop app's sidebar may not list it.

To continue the old session's work inside the current conversation instead, use the `load` skill of this plugin.
