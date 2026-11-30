# claude-ferry

Back up Claude Code sessions to a folder synced by Google Drive (or any cloud client), then on another PC restore only the sessions you want, re-link them to project folders whose names or layout differ, and either resume the original session or load its context into the current one.

## Install

```powershell
claude plugin marketplace add kyu0204/Claude-ferry
claude plugin install claude-ferry@claude-ferry
```

Restart the Claude desktop app (or start a new CLI session) afterwards.

## Skills

| Skill | What it does |
|---|---|
| `/claude-ferry:backup` | Set the vault folder, back up sessions now |
| `/claude-ferry:resume` | Find a session, restore it (path remapping), open it with `claude --resume` in a new terminal |
| `/claude-ferry:load` | Turn an old session into a digest and continue its work in the current conversation |
| `/claude-ferry:link` | Link chosen sessions to their git/GitHub state; list or unlink them |

Hooks (all idle until a vault is set):

| Hook | What it does |
|---|---|
| `SessionEnd` | Backs up the finished session; refreshes the git snapshot of a linked session |
| `SessionStart` | Brings every linked session on this PC up to date from the vault; warns when the window just opened holds an older copy than the vault, or when a linked session's clone is behind |
| `UserPromptSubmit` | `ferry save` (see below); otherwise passes the prompt on in a few milliseconds without starting PowerShell |

Hook messages are shown to you only; nothing is added to the model's context, so the hooks cost no tokens.

## Saving mid-session: `ferry save`

A running session is saved when it ends. To save it earlier (for example before moving to another PC), send exactly `ferry save` in the chat. The hook backs up the session at once and shows the result; the message is not sent to Claude, so it costs no tokens. Like any backup it never overwrites a vault copy that has turns this PC lacks.

When the session is linked to a repository (`link`), `ferry save` also pushes it: committed work only, never forced; a branch with no upstream is pushed to `origin` under its own name; uncommitted changes are listed, not committed. `vault.ps1 save -Id <prefix>` or `save -All` does the same from a terminal for chosen or all linked sessions.

There is no periodic backup: Google Drive re-uploads a whole file on every change, which for a large transcript means tens of megabytes every few minutes.

## One window per session (off by default)

The same session open in two windows on one PC (for example the desktop app and `claude --resume` in a terminal) would write two branches into one transcript. `config -Lock on` turns on a lock in `%TEMP%\claude-ferry-locks\<session-id>` that prevents that, with or without a vault (`config -Lock off` turns it off). While it is on, each prompt starts PowerShell for the check (about 0.3 s).

- the first window to start or send a prompt holds the session (the lock records its Claude Code process id);
- a second window gets a warning when it opens, and its prompts are refused before they reach the model;
- the lock is released when the holding window ends, and a lock whose process is gone is taken over silently;
- send exactly `ferry takeover` in a window to move the lock there (for example when the other window hangs).

To work on a session in two windows at once, open a copy: `claude --resume <id> --fork-session`.

## Keeping copies in step

Transcripts only grow, so two copies of a session are compared line by line (each line's `uuid`, or a hash of the line without its `cwd`, so copies restored under another folder still compare equal):

- one copy is a prefix of the other: the longer one wins. A backup copies this PC's newer turns to the vault; `sync` (and the SessionStart hook, for linked sessions) copies the vault's newer turns to this PC, rewriting `cwd` into this PC's folder.
- both copies added turns: nothing is overwritten. The backup sets this PC's copy aside in `<vault>\conflicts\`, and `sync -Id <id> -Prefer local|vault` picks the winner (the loser is kept in `conflicts\`).
- a copy written in the last 2 minutes is treated as open in a window and is not replaced (`-Force` overrides).

A running window cannot reload its conversation, so when the conversation went on at another PC, close the window and reopen it with `open -Id <id>`, which syncs first.

## Linked sessions

Only sessions you pick are linked (`link -Current` or `link -Id <prefix>`, optionally `-Group <name>`). The repository is the one of the session's folder, or the one pinned with `-Repo <folder>` when the work lives elsewhere; `-NoRepo` keeps only the conversation. Each gets `<vault>\links\<id>.json` with the repository's `origin` remote, branch, HEAD, whether HEAD is pushed, uncommitted tracked files, the untracked count, the commits the session made, and its group. Nothing is written to the repository or GitHub.

A linked session that is only in the vault is restored on another PC into the clone whose `origin` matches (searched among the folders of this PC's sessions and two levels under the user folder, Documents, source\repos, and `config -SearchRoot` folders).

`check -Id <prefix>` fetches and compares the clone with the git snapshot: `same`, `ahead` (newer, fine), `behind` (`-Pull` fast-forwards when clean and on the same branch), `not-pushed` (push from the original PC first), `diverged`, `missing`, `not-a-repo`. `open` syncs the transcript, runs the check, and refuses unless both are fine (`-Force` overrides).

Groups tie together sessions of one piece of work; `digest -Group <name>` writes one digest of all of them, oldest first, for the `load` skill.

`digest -New` (used by the `load` skill) remembers, per conversation, how far each session was loaded (`~/.claude/claude-ferry-loaded.json`). Loading the same session again in that conversation gives only the turns added since, or "No new turns"; the whole session is given again when the loaded part changed or the conversation id is unknown.

## Script

Everything goes through `scripts/vault.ps1` (Windows PowerShell 5.1+):

```powershell
vault.ps1 config -VaultDir "G:\My Drive\claude-sessions"
vault.ps1 backup -All
vault.ps1 list [-Source vault|local|<folder>] [-Filter text]
vault.ps1 restore -Source <folder> -Id a1b2c3d4 -ProjectPath "D:\work\my-app" [-WithMemory]
vault.ps1 restore -Source <folder> -All -PathMap @{ 'C:\Users\me\Documents\pjt' = 'D:\dev' }
vault.ps1 open -Id a1b2c3d4 [-Fork] [-PrintOnly]
vault.ps1 digest -Id a1b2c3d4 [-Source vault] [-New]
vault.ps1 digest -Group my-feature [-New]
vault.ps1 link -Current | -Id a1b2c3d4 [-Group my-feature] [-Repo "D:\work\other-app" | -NoRepo]
vault.ps1 links [-Group my-feature]
vault.ps1 unlink -Id a1b2c3d4
vault.ps1 sync -Id a1b2c3d4 | -All [-ProjectPath "D:\work\my-app"] [-Prefer local|vault] [-Force]
vault.ps1 check -Id a1b2c3d4 [-ProjectPath "D:\work\my-app"] [-Pull] [-NoFetch]
vault.ps1 config -SearchRoot "D:\dev","E:\work"
```

Vault layout mirrors `~/.claude/projects`: `<vault>\projects\<project-folder>\<session-id>.jsonl`, the session's side folder, the project's `memory\`, plus `<vault>\heads\` (line count and last line of each vault copy), `<vault>\links\`, `<vault>\conflicts\`, and `<vault>\titles.json` with the desktop app's session titles. To restore only some sessions, download just those `.jsonl` files (and their same-named folders) into any folder and pass it as `-Source`.

## How re-linking works

Claude Code files a session under a folder named after the project path, with every non-alphanumeric character replaced by `-`, and records the path as `cwd` in each line. `restore` writes the session into the folder for the new path and rewrites the recorded `cwd` values (sub-folders included). Paths mentioned inside the conversation text are left as they were.

## Limits

- `open` uses the Claude Code CLI; it must be signed in (`claude auth login`). Sessions restored this way may not appear in the desktop app's sidebar.
- Running the same session on two PCs at the same time splits it; the copies are kept apart as a conflict, never merged.
- Google Drive must have finished syncing the vault before the other PC reads it.
- Transcripts can contain secrets you pasted; keep the vault private.

## License

MIT
