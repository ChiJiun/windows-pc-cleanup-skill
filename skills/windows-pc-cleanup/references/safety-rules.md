English | [繁體中文](zh-TW/safety-rules.md)

# Safety Rules and Confirmation Checkpoints

## Always ask the user first

| Action | What the confirmation must make clear |
|---|---|
| Deleting or emptying any file or folder | Path, count, size, whether it rebuilds automatically, whether it can be undone |
| Permanently deleting user data (emptying the Recycle Bin, deleting a VM, deleting user files without the Recycle Bin) | Confirm separately, and state plainly that it **cannot be undone** |
| Direct deletion of Category A temp files and caches (`clean-old-files.ps1` without `-Recycle`, `clear-folder.ps1`) | May be asked together with the rest of Category A, but you must say explicitly that it is "deleted directly and does not go to the Recycle Bin"; if you did not say so, it does not count as approval |
| Uninstalling software | Which official uninstaller will be used, and whether data inside the program goes with it (game saves, apps inside an emulator) |
| Ending a process | Who started it and whether someone might be using it; processes belonging to other sessions are left alone by default |
| Changing settings (startup, scheduled tasks, registry, power plan, services) | The original value, the new value, and how to change it back |
| Moving user files | Show a preview list first; call out sensitive files separately |
| Actions that need administrator rights | Hand them to the user to do, with steps |
| Removing a git worktree or project artifacts | The verdict and its reasons from `scan-git-projects.ps1`, the size, the git-ignored items the worktree preview says are deleted with it, that the branch is kept (worktree) or how to rebuild (artifacts), and that the deletion is permanent |

Approval covers only what was asked at that moment. For example, approving "Category A" does not approve Category B, and approving deletion of the TEST1 VM does not approve deleting any other VM.

## Never do

- Delete, move, end a process, or change a setting without confirmation.
- Delete data that a junction points to on another drive and that is still in use (for example `C:\Users\<user>\anaconda3` → `D:\...\anaconda3`).
- Delete a folder with `Remove-Item -Recurse`. In Windows PowerShell 5.1 it follows junctions and directory symlinks inside the folder and deletes what they point to. Use `clear-folder.ps1` or `Remove-PccTree` (in `common.ps1`), which remove links as links.
- Work around a refusal from `clean-old-files.ps1`, `clear-folder.ps1` or `organize-plan.ps1` (for example by pointing a junction at the folder or deleting by hand). The refusal means the location holds system, program or personal data.
- "Uninstall" a program by deleting its install folder.
- Open or read files that look like they contain passwords, recovery codes, IDs, or financial data; or send such file names or contents to any external service.
- Try to bypass UIPI, UAC, or any other permission boundary (for example by scripting clicks on an elevated window).
- Report estimates to make the numbers look better; report only measured values, and label any estimate as such.
- Clean temp data or processes of AI tools, IDEs, or dev servers that are currently running.
- Delete a whole git repository by script, or remove a worktree with `--force`. A repository marked `removable` is still deleted by the user.
- Treat a repository as safe to delete when it has uncommitted, untracked or stashed changes, unpushed commits, no remote, gitignored files that exist only there (such as `.env`), or when the local remote-tracking record cannot confirm it is pushed (a branch without an upstream, an upstream ref that is gone, a record older than 30 days or of unknown age, a branch not merged into the default branch, commits only on local tags or other non-branch refs). Those are always `keep`.
- Remove a worktree when it, or its git admin folder (`.git/worktrees/<name>`), contains junctions or symbolic links, or when it contains another git repository; delete a project artifact folder that contains a `.git` or a bare repository.
- Run commands named in a repository's own git config (fsmonitor, filters, hooks) while scanning or removing, or run any network git command (`fetch`, `ls-remote`, `push`) in a repository; see `cleanup-catalog.md`. When current remote status is needed, the user runs `git fetch` themselves and scans again.
- Run git in a repository that is on a network location or whose files name a network path (UNC path, `file://host/`, network drive); git would connect to that computer. The check is a whitelist: git runs only when every path named in the repository's settings and pointer files is proven to be on a local fixed drive (no UNC or device path, no network / removable / `subst`-to-network drive, no link pointing elsewhere), the files are plain UTF-8, and no other config line looks like a network or device path (two separators in a row outside a URL scheme such as `https://`, `\??\`, `GLOBALROOT`, `%(prefix)`, `file:`, NUL or a trailing backslash). Anything it cannot prove safe also blocks git. Such repositories are `keep` (`network-path` / `unverified-paths`).
- Look for git repositories in `Downloads`, `Desktop`, OneDrive, temp folders or `AppData`. By default the git scan looks only in common developer folders (see cleanup-catalog); `-Roots` should not point at places with files of unknown origin.
- Change git's safety settings (for example `safe.directory`) to read a repository git refuses.

## Dry runs and logging

- Every script that changes files runs as a dry run by default; `-Apply` is required to act.
- Every real action must appear in `actions.jsonl`, including skipped and pending items, so the report is complete.
- Deleting old files and organizing files must leave a per-file record (`clean-old-files-*.log`, `organize-log-*.csv`).
- A copy of the organize log and the undo script must also be kept inside the organized folder, so the changes can still be undone if the session folder is cleaned up.
