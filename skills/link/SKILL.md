---
name: link
description: Link chosen Claude Code sessions to their project's git/GitHub state so another PC can check its clone is current before resuming them. Use when the user wants a session tied to its commits, wants to see which sessions are linked, or wants to unlink one.
---

# session-vault: link

The script is `${CLAUDE_PLUGIN_ROOT}/scripts/vault.ps1`. If that variable is not substituted, find `vault.ps1` under `~/.claude/plugins` (path containing `session-vault`). Run it with PowerShell:
`powershell -NoProfile -ExecutionPolicy Bypass -File <vault.ps1> <command> ...`

Only sessions the user picks are linked. A linked session gets a snapshot in `<vault>\links\<session-id>.json`: repository root, `origin` remote, branch, HEAD (and whether it is pushed), uncommitted tracked files, untracked count, and the commits the session made (from `git commit` output and the times its shell calls ran `git commit`). The snapshot is refreshed every time the session ends, on whichever PC ran it. Nothing is written to the repository or GitHub.

A linked session also follows you between PCs: whenever a session starts on a PC, the SessionStart hook brings every linked session on that PC up to date from the vault (restoring it when it is not there yet and a clone of its repository is found), and warns when the window that just opened holds an older copy than the vault.

## Steps

- Link the current session: run `link -Current` from the session's project folder. Check that the printed id is this session (the scratchpad path or transcript path holds it); if not, pass `-Id <prefix>`.
- Link a past session: find it with `list -Source local -Filter <text>`, then `link -Id <prefix>`.
- When the session's work lives in another folder than the session's own (for example the session ran in one project but built another), pin it: `-Repo "<repo folder>"`. On another PC the pinned repository is found by its remote.
- To keep and sync only the conversation, with no repository: `-NoRepo`.
- Group sessions that belong to one piece of work: add `-Group <name>` (also works on a session that is already linked). `links -Group <name>` lists a group; the `load` skill can read a whole group with `digest -Group <name>`.
- Show linked sessions: `links`.
- Bring linked sessions up to date by hand: `sync -All` or `sync -Id <prefix>` (see the `resume` skill for the statuses).
- If clones live outside the user folder, Documents or source\repos, add the folders: `config -SearchRoot "D:\dev","E:\work"`.
- Stop linking: `unlink -Id <prefix>` (removes only the snapshot file; the backup stays).

Report what the link printed: branch, HEAD, pushed or not, uncommitted changes, commits found. If HEAD is not pushed, the repository has no remote, or there are uncommitted changes, say that another PC will not get that work from GitHub, and offer to push or commit (ask first; never push on your own).

On another PC, the `resume` skill runs `check` before opening the session, and a SessionStart hook warns when a resumed linked session's clone is not current.
