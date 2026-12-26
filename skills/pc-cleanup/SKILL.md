---
name: pc-cleanup
description: Full scan, tiered cleanup, file organization, and hardware/software health check for a Windows PC, ending with a traceable HTML report. Every step that changes the computer requires the user's explicit confirmation first and leaves a log with a way to undo it. Use when the user wants to clean up the PC, free disk space, says the PC is slow or low on memory, wants to organize the Downloads folder or desktop, check PC health, or see whether anything looks abnormal in Task Manager, or asks for a Windows disk cleanup / PC cleaner. Also use for Chinese requests such as 「清理電腦」「釋放磁碟空間」「電腦變慢」「記憶體不夠」「整理下載資料夾／桌面」「檢查電腦健康」「看工作管理員有沒有異常」. Not for macOS, Linux, or servers.
---

English | [繁體中文](SKILL.zh-TW.md)

# Windows PC Cleanup and Health Check

Goal: get the PC back to a clean, responsive state **without breaking anything or deleting data the user still wants**, and be able to explain afterwards exactly what was done and how to undo it.

## Core principles (apply to every step)

1. **Look, then ask, then act.** Scans are always read-only. The git scan never runs git and never reads any file inside `.git`; it only lists repositories, their sizes and modification times from the file system, and looks only in common developer folders by default (never Downloads, Desktop, OneDrive, temp or AppData). Before any delete, move, uninstall, process kill, or settings change, explain what will be done, how big the impact is, and whether it can be undone, then wait for the user's explicit approval. Approval for one batch never carries over to the next.
2. **Dry run by default.** `clean-old-files.ps1`, `clear-folder.ps1`, `organize-apply.ps1`, and `organize-undo.ps1` only list what they would do unless you pass `-Apply`. Run a dry run first, show the user the numbers, and add `-Apply` only after they agree.
3. **If it can go to the Recycle Bin, do not delete it permanently.** Permanently deleting user data (emptying the Recycle Bin, deleting a VM, `unregistervm --delete`, deleting user files without going through the Recycle Bin) requires its own separate confirmation, and you must state plainly that it **cannot be undone**.
   - **The only exception is Category A temp files and caches** (old Temp files, application caches, package manager caches). They rebuild automatically and have no recovery value; sending them to the Recycle Bin only slows things down and wastes space. So `clean-old-files.ps1` (without `-Recycle`) and `clear-folder.ps1` delete them directly. When asking about Category A, you must say explicitly that "these are deleted directly and do not go to the Recycle Bin." Approving Category A counts as approving this only if you said it; if you did not, it does not count.
   - Scripts that send items to the Recycle Bin check first whether the item will actually fit (on network or removable drives, when the Recycle Bin is disabled, or when an item exceeds its size limit, Windows silently deletes it permanently). Items that will not fit are left in place and logged as failed. Report this to the user, and either use a quarantine folder or ask them again.
4. **Log every action.** Actions done with this skill's scripts are written to `actions.jsonl` automatically. Anything done with other commands (`conda clean`, `docker builder prune`, an official uninstaller, deleting a VM by hand) must be logged right away with `log-action.ps1`, using the measured difference from `measure-free.ps1` before and after as the space freed. Items the user decides not to do, or to do later, are also logged with `-Result skipped` / `pending`.
5. **Be honest with numbers.** Keep estimates and measured values separate. If the measured result is smaller than expected, find out why and correct what you said earlier (common causes: hard links counted twice, a junction meaning the space is actually on another drive, other programs writing at the same time).
6. **Do not touch anything outside this task.** Other AI sessions, dev servers, and programs the user is running are only reported, never terminated, even if they look like leftovers, unless the user explicitly says so.
7. **For sensitive files, look at file names only.** Never open files such as passwords, recovery codes, IDs, or bank statements, and never send their contents or names to an external service. Just remind the user to move them to a password manager or another safe place. `organize-plan.ps1` prints only the number of sensitive files and where they go, never their names; if they need checking, ask the user to open the plan CSV themselves.

See [references/safety-rules.md](references/safety-rules.md) for the detailed rules.

## Environment

- The scripts live in `scripts/windows/` next to this file and work with both Windows PowerShell 5.1 and PowerShell 7. Run them with `powershell -ExecutionPolicy Bypass -File <script> ...`. The `scripts/windows/...` paths in the examples below are relative to this skill's folder; if the current directory is different, use the full path (for example `%USERPROFILE%\.claude\skills\pc-cleanup\scripts\windows\...`, or wherever the plugin is installed).
- The scripts are saved as **UTF-8 with BOM** (without a BOM, 5.1 misreads the non-ASCII text in them). Keep the BOM when editing.
- When Windows PowerShell 5.1 is started from PowerShell 7 through another process (bash, cmd, node, an agent), it can inherit PowerShell 7's `PSModulePath`, and some built-in commands (such as `Get-FileHash`) are then not found. The scripts do not depend on the affected commands; use them yourself only after checking that they work.
- Most scans do not need administrator rights. Items that do (Windows Update cache, system Temp, `Optimize-VHD`, WinSxS analysis, restore point usage, Minidump, Prefetch) are listed as "for the user to do", with steps. The scripts never try to elevate and do not fail without admin; they mark such values as `needs-admin`.
- Common PowerShell pitfalls are in [references/powershell-pitfalls.md](references/powershell-pitfalls.md).

### Language

- **Reply in the user's language.** When creating the session, pass the matching `-Lang` to `new-session.ps1` (`zh-TW` if the user writes in Chinese, `en` otherwise). It is recorded in `baseline.json`, and every later script in the same session uses it automatically.
- Every script accepts `-Lang zh-TW` or `-Lang en`, which sets the language of its output messages and of the HTML report. Without `-Lang`, the language is resolved in this order:
  1. the `PCC_LANG` environment variable
  2. the language recorded in the session's `baseline.json` (written by `new-session.ps1 -Lang`)
  3. the system UI language (`zh*` uses `zh-TW`, anything else uses `en`)
- Note that `PCC_LANG` takes precedence over the session's recorded language. If `PCC_LANG` is set and differs from the user's language, pass `-Lang` explicitly to every script.
- File organization rules follow the same language when no `-RulesFile` is given: `assets/organize-rules.default.json` uses Chinese folder names (such as 文件, 圖片), and `assets/organize-rules.en.json` uses English folder names (such as Documents, Images).

## Workflow

### 0. Create a session

```powershell
$S = powershell -ExecutionPolicy Bypass -File scripts/windows/new-session.ps1 -Lang en   # prints the session folder path; use -Lang zh-TW for Chinese-speaking users
```

Pass `-SessionDir $S` to every script after this. `baseline.json` records the starting disk space and the session language; the report uses it to compare before and after.

### 1. Read-only scan

Run these in order (they can run in parallel):

| Script | What it covers | Notes |
|---|---|---|
| `scan-overview.ps1` | Hardware, disks, memory, top memory consumers | A few seconds |
| `scan-cleanup-targets.ps1` | Temp, caches (every Chrome / Edge / Brave profile, Firefox, Teams, VS Code, Slack, Spotify, Zoom, Steam shader cache, package managers including Cargo, Go, Maven, pnpm), Recycle Bin, Docker, junctions under the user folder | Flags the actual drive and whether a program is using it. npm / pip / uv / pnpm / yarn / Go locations come from their own commands (`npm config get cache` etc.) when installed. Add `-SkipToolQueries` to skip those commands. A tool is run only when it was found through a full-path entry of `PATH` (one that starts with `X:\`, `X:/` or `\\server\`). If `PATH` contains `.`, a relative entry or an incomplete entry (`node_modules\.bin`, `C:foo`, `\foo`, `/foo`) and the tool was found through it, the tool is not run: it is recorded in `toolQueriesSkipped`, the output says so, and the default location is used. `dockerStatus` says what happened with Docker: `ok` (usage is in `docker`), `no-result` (installed, but not running or the query failed; this is not a scan error), `not-installed`, `not-run` (see `toolQueriesSkipped`) |
| `scan-startup.ps1` | Startup items (including whether they are disabled), scheduled tasks that run at logon | |
| `scan-large-items.ps1` | Large files; folder sizes at every drive root (**including the system drive**), in the user folder, `AppData\Local` and the Windows folder | One pass per drive with a fast walker; a full drive usually takes a few minutes. **Run it in the background.** Folders unreadable without admin are counted in `rootTotals.UnreadableDirs` (sizes are lower bounds) |
| `scan-system-items.ps1` | System items: `Windows.old`, `$WINDOWS.~BT` / `~WS`, `hiberfil.sys`, `pagefile.sys` / `swapfile.sys`, restore points and shadow copies, WinSxS, Delivery Optimization cache, Windows Error Reporting, Minidump / `MEMORY.DMP`, thumbnail cache | All category C. Values that need admin (WinSxS analysis, shadow storage, Minidump) are marked `needs-admin` with steps in `AdminSteps`; never try to elevate |
| `scan-installed-apps.ps1` | Installed programs from the Uninstall registry keys (HKLM 64/32-bit, HKCU): publisher, version, install date, estimated and measured size, location, whether an `UninstallString` exists, last-used hints | Lists only, never uninstalls. 2-4 minutes (most of it measuring install folders; `-SkipFolderSize` takes under a minute) |
| `scan-dev-artifacts.ps1` | AI tool workspaces (Claude Code `Temp\claude` sessions with project, title and the biggest folders in the scratchpad; Codex `Documents\Codex` tasks; Claude / ChatGPT / Codex Store-app caches under `Packages`), large images and archives (`.img`, `.iso`, `.vhd(x)`, `.vmdk`, `.qcow2`, `.wim`, large `.zip` / `.7z`; actual size of sparse files), and build artifacts (Rust `target`, outermost `node_modules`, Python `.venv` / `venv`, `__pycache__`, `.next` / `.nuxt` / `.turbo`, project `.gradle`, `build` / `dist` next to a project file, `.pytest_cache`, `.mypy_cache`, plus the other kinds `scan-git-projects.ps1` knows, from the same rules: .NET `bin` / `obj`, Maven `target`, Unity `Library` / `Temp`, Flutter `build`, PHP `vendor` and so on, listed as `Kind` = `project-artifact` with the kind in `Extra.artifactKind`, risk B) | Read-only; runs no external tool; writes `dev-artifacts.json`. Every item has `InUse` with reasons, `Risk`, `Method` and `CheckBefore`. Walks all fixed drives (or `-Roots`), skipping Windows, Program Files, `$Recycle.Bin`, System Volume Information and junctions; `-MaxDepth` (default 12). A full drive takes minutes: **run it in the background.** Artifacts inside git repositories and worktrees are listed too, marked `InGitRepo` with `GitRepo` (the outermost repository folder); `gitRepoArtifacts` lists all of them. `scan-git-projects.ps1` may list some of the same artifacts: `build-report.ps1` merges entries with the same full path and counts them once, so do not add the two scans' numbers yourself. Program-managed locations (`AppData` other than temp, `~\.vscode`, `.cargo`, `~\.codex`, `~\go`, `site-packages` and so on) are not listed, except artifacts inside a git repository found there (for example a Codex worktree under `~\.codex\worktrees`, or `~\go\src\...`): those are listed with `Extra.toolManagedLocation`, at least risk B; such a repository may be another program's or plugin's own git clone, and that program may need to be reinstalled after it is deleted, so tell the user. `-Roots`, `-CodexDirs`, `-ClaudeTempDir` and `-ClaudeProjectsDir` must be on a local fixed drive (UNC and network drives are skipped and recorded in `skippedPaths`; a `-Roots` folder that does not exist is recorded there too). Git repositories inside a session or task are flagged in `Extra.containsGitRepos`, from names only (`.git` folder, `.git` file, `.git` link, or HEAD + `objects` + `refs` without `index` for a bare repository); like `scan-git-projects.ps1` it never runs git and never opens files inside `.git`. AI workspace sizes are actual allocation (sparse images count only allocated space). WSL / Docker / attached virtual disks are listed separately in `excludedImages` |
| `scan-app-data.ps1` | Space found by **general rules** instead of a per-app list: cache folders by name (`Code Cache`, `GPUCache`, `ShaderCache`, `DXCache`, `Cache`, ... anywhere in `AppData`, and every tool folder under `~\.cache`), old versions next to a newer one (`IntelliJIdea2024.1` beside `IntelliJIdea2026.3`, `chromium-1091` beside `chromium-1140`) whose files have not changed in 90 days, and large data folders (`~\.ollama`, `~\.android`, big `AppData` folders) with how much of them is untouched | Run after `scan-cleanup-targets.ps1` so the same locations are not listed twice. Known apps get their official cleanup method in `Hint` (Playwright, JetBrains, Ollama, DirectX shader cache, editor extensions, Android, Docker, LM Studio, Hugging Face). Items are A (engine caches) or B |
| `scan-git-projects.ps1` | Every git repository in the common developer folders (`source`, `repos`, `Code`, `Projects`, `dev`, `GitHub` in the user folder, `Documents\GitHub`, and `Code`, `src`, `repos`, `Projects`, `dev`, `GitHub` at each drive root; never `Downloads`, `Desktop`, OneDrive, temp or `AppData`), from the file system only: path, total size, the size of rebuildable project artifacts (`node_modules`, `target`, `.venv`, `bin`/`obj`, ... identified by folder name and the project file next to it), the last-modified time of its files, and whether `.git` is a folder, a file (a linked worktree or submodule) or a link (not followed) | **Never runs git and never reads any file inside `.git`** (no `HEAD`, config, `FETCH_HEAD` or `.git` file content); it only lists names, sizes and times and follows no junction or symbolic link. So it does not know whether a repository has uncommitted or unpushed work, and gives no keep / removable verdict. Tell the user: "this tool does not run git; check yourself whether it is pushed" (for example `git status`, `git stash list`, `git log --branches --not --remotes`). Why: a repository may come from someone else, and its settings or pointer files can make git (or PowerShell reading them) connect to another computer over SMB, or run commands named in the repository. `-Roots` scans other places on a local fixed drive; do not point it at `Downloads` or other places with files of unknown origin. The scanned folders are listed in the output |
| `health-check.ps1` | CPU breakdown, memory, disk health and free space (stricter thresholds for the system drive), battery, devices, Defender, event logs, Windows Update errors, duplicate / leftover processes, performance settings (power plan / mode, Storage Sense, non-Microsoft auto-start services, SSD TRIM, drive optimization schedule, background apps) | See step 5. Settings are only read, never changed |
| `scan-memory.ps1` | Memory culprits: commit and its limit, page file, Standby / Modified, compressed memory, kernel pools; per-application totals (child processes grouped under their root app), leftover processes whose parent exited with their likely source, processes that kept growing while sampled, WSL usage and `.wslconfig` | Samples for 30 seconds by default (`-SampleSeconds 0` skips sampling). Run it first when the user says the PC is slow or low on memory. Read-only; writes `memory.json`. Command lines in the result have the user name, computer name and common secret forms (`--token x`, `PASSWORD=x`, `-u user:pass`, `Authorization:` / `Cookie:` headers, known token formats) replaced; this is pattern matching and can miss a secret, so look before passing a command line on |

`scan-system-items.ps1` also reports whether Compact OS is on (`compact-os`, with the system drive's free space); it is a setting to suggest, not something to delete.

Do not tell the user "you can free X GB" while scans are still running. Wait until all results are in and double counting has been removed.

### 2. Tiered report; let the user decide

Group the results into three categories and present them as a table (item, size, actual location, how to clean, whether it can be undone):

- **Category A (low risk)**: caches and temp files that rebuild automatically when deleted. For example: Temp files older than 7 days, browser / Teams / VS Code caches (close the program first), package manager caches (use the official commands), crash dumps, engine caches found by `scan-app-data.ps1`.
- **Category B (user's judgment)**: generic `Cache` folders, old app versions and large data folders from `scan-app-data.ps1`, git projects and their project artifacts (only after the user has checked with git that the work is pushed), old conda environments, virtual machines, emulators, games, installers and duplicates in Downloads, old session temp data from AI tools. For each item, give the user something to decide with (last used, likely purpose, what the config files say), not just a size.
- **Category C (user must do it, or needs admin rights)**: system Temp, Windows Update cache, everything from `scan-system-items.ps1` (Windows.old, upgrade temp files, hibernation file, restore points, WinSxS, Delivery Optimization, error reports, memory dumps, thumbnail cache), compacting virtual disks, turning on Compact OS, replacing the battery, updating drivers. Give the official method (for example Settings > System > Storage > Temporary files, Disk Cleanup, or `powercfg /h off` with its side effects) and let the user do it. Page and swap files are listed for reference only: never suggest deleting them.

Results from `scan-dev-artifacts.ps1` go into the same three categories using each item's `Risk`, but present them as their own group ("Build artifacts and AI workspaces") with `InUse`, last write and `CheckBefore`, because the user has to judge whether each project or session is finished (see the rules in step 3). Claude Code sessions, Codex tasks, Python venvs and large images are category B.

Use `AskUserQuestion` (multi-select) to let the user pick. When the user asks "what is this?", investigate read-only before answering; do not guess.

See [references/cleanup-catalog.md](references/cleanup-catalog.md) for how to clean each location and what to watch out for.

### 3. Carry out the approved items

- Right before each item, check again that the related program is not running. If it is, skip the item and log it as `skipped`.
- Temp: `clean-old-files.ps1 -Path $env:TEMP -OlderThanDays 7 -ExcludeTopLevel claude -Apply` (dry run first, without `-Apply`). Files are deleted directly, not sent to the Recycle Bin (see the exception in core principle 3).
- Cache folders: `clear-folder.ps1 -Path <path> -ProcessNames <program> -Apply`. Also deleted directly. Junctions and symlinks inside the folder are removed as links only; the data they point to is never touched.
- Both scripts refuse system and program folders, a drive root, the user profile itself, a whole `AppData` / `Local` / `Roaming` / `LocalLow`, the `PCCleanup` session folder, and (without `-Recycle`) personal folders such as Documents, Desktop, Downloads, Pictures and OneDrive. The check uses the final resolved location. If a script refuses, do not look for a way around it; tell the user and use the Recycle Bin or a manual step instead.
- Package managers: `conda clean --all -y`, `npm cache clean --force`, `pip cache purge`, `uv cache clean`, `pnpm store prune`, `docker builder prune -f`. Run `measure-free.ps1` before and after, then log the measured difference with `log-action.ps1`.
- Finding software to remove: `scan-installed-apps.ps1` lists programs by size with install date and a last-used hint. Explain how reliable the hint is: UserAssist only records launches from Start, the desktop or File Explorer; Prefetch needs admin; folder modification times are weak hints. "No record" does not mean "never used". Programs that share or sit inside another program's folder (Office components, games inside the Steam folder) are marked so sizes are not added twice.
- Software: always use the official uninstaller (the `UninstallString` in the registry); never just delete the program folder. Ask the user to click through GUI uninstallers themselves. Afterwards, check for leftovers (program folder, `AppData`, Start menu shortcuts, startup items) and log any cleanup of them too.
- Git repositories, worktrees and project artifacts are never deleted by a script in this version. `scan-git-projects.ps1` only lists them; the user checks with git themselves (`git status`, `git stash list`, `git log --branches --not --remotes`, `git status --ignored` for artifacts) and deletes what they decide to delete themselves (`git worktree remove` for a worktree, the Recycle Bin for a whole repository). Do not run git in the user's repositories on their behalf to make that call.
- Old app versions and generic caches from `scan-app-data.ps1`: prefer the app's own method in `Hint` (for example `npx playwright uninstall`, `ollama rm <model>`, JetBrains Help > Delete Leftover IDE Directories, Disk Cleanup for the DirectX shader cache). Otherwise close the app (check `RunningApps`) and use `clear-folder.ps1`. Never delete large data folders such as model stores by hand.
- Virtual machines: confirm the VM is powered off with `VBoxManage showvminfo`, then run `VBoxManage unregistervm <name> --delete`. This is a permanent deletion.
- Recycle Bin: empty it only if the user has explicitly agreed to **permanent deletion**.

#### Build artifacts and AI workspaces (`scan-dev-artifacts.ps1`)

- **Items with `InUse = true` are off limits**: a running Claude Code / Codex session, a folder an agent or editor is working in, a project that is building. Report them and do not touch them, even if they look abandoned (core principle 6). Re-check right before acting, because "in use" is only inferred from process working directories, command lines and recent writes.
- Ask the user about every item; never batch-approve a whole category. Go through `CheckBefore` with them (for example: is the branch merged, is there anything left in the scratchpad or `outputs`).
- None of these go through `clear-folder.ps1` / `clean-old-files.ps1`, and the desktop app never cleans them automatically. Use the tool's own command where there is one: `cargo clean`, `gradlew --stop`. Whether git repositories and worktrees are pushed or merged is not judged by this script or by `scan-git-projects.ps1` (neither runs git); the user checks that in the repository themselves, as described above. A Claude session or Codex task whose `Extra.containsGitRepos` is not empty must not be deleted as a whole until the user has confirmed every repository in it is pushed with nothing left to keep; a worktree inside is removed by the user with `git worktree remove` first (uncommitted changes are lost). If `Extra.unreadableDirs` is above 0, tell the user it is not certain the folder holds no repository. Items with `Extra.toolManagedLocation` sit in a program's own folder (for example a Codex worktree): confirm with the user that the program is not using them before anything is deleted. Delete `node_modules` only when there is a lockfile so `npm ci` / `pnpm install` / `yarn install` can rebuild it; suggest `pip freeze > requirements.txt` before removing a venv.
- Claude Code temp: delete a single ended session folder (`Temp\claude\<project>\<session id>`), never the whole `Temp\claude`. Codex tasks: make sure anything needed in `outputs` has been moved first.
- Large images: deleting is a permanent deletion of user data unless sent to the Recycle Bin (multi-GB images usually do not fit), so confirm separately and say it cannot be undone. The size listed is the actual allocation (`Extra.allocatedBytes`); a sparse image frees less than its nominal size.
- After cleaning Rust targets, suggest setting a shared `CARGO_TARGET_DIR` (for example a user environment variable pointing to one folder) so worktrees and experiments stop creating a multi-GB `target` each. Mention the trade-off: projects then share one build lock, and `cargo clean` in one project clears it for all.
- Log each action with `log-action.ps1` using the measured difference from `measure-free.ps1`.

### 4. File organization (e.g. Downloads)

1. `organize-plan.ps1 -Root <folder>` produces a plan CSV (nothing is moved). Without `-RulesFile`, the rules file is picked by language: `zh-TW` uses `assets/organize-rules.default.json` (Chinese folder names), `en` uses `assets/organize-rules.en.json` (English folder names). To customize, copy one, edit it, and pass it with `-RulesFile`.
   - Files that are still downloading (`.crdownload`, `.part`, `.partial`, `.opdownload`, `.download`, `.tmp`, `.!ut`, `.bc!`, `.aria2`) and files or folders modified in the last 10 minutes are left out of the plan (the count is printed). Change the window with `-MinAgeMinutes`, and the extensions with `inProgress.extensions` in the rules file.
   - The script refuses to organize a drive root, the user profile folder itself or anything above it, system and program folders, the default user profile, `.ssh` / `.gnupg`, or `AppData` (only subfolders under Temp are allowed), because subfolders get moved wholesale. The check uses the final resolved location (after junctions, symlinks, 8.3 short names, and local admin shares), and it also refuses if the final location cannot be resolved. Add `-AllowUnsafeRoot` only when the user explicitly asks for it and understands the risk.
2. Agree with the user on how to organize (by type, type + topic, or type + year), and what to do with installers, duplicates, archives that have already been extracted, and subfolders.
3. Show the user a preview: file count per folder, which files went into each topic, and which files will be removed and why. If something is misclassified, adjust the rules and regenerate the plan. **Call out sensitive files explicitly.**
4. Only after the user agrees, run `organize-apply.ps1 -Plan <plan> -Apply`. The log and `organize-undo.ps1` are copied into a log folder inside the organized folder (named by `logFolder` in the rules file; `_整理紀錄` in the Chinese rules, `_organize-logs` in the English rules), so the changes can be undone even if the session folder is deleted.
   - Removed items go to the Recycle Bin by default; anything that will not fit is left in place and logged as `FAILED`. If every item must be restorable with `organize-undo.ps1`, add `-QuarantineDir <quarantine folder>`.
   - Items sent to the Recycle Bin are marked `(RecycleBin)` in the `Final` column of the organize log CSV; this marker is the same in every language. `organize-undo.ps1` still reads the legacy `(資源回收筒)` marker in older logs.
   - Before a duplicate is removed, the script re-checks that the copy being kept still exists and still has identical content; otherwise the duplicate is skipped. When creating the plan, the script reads only files that have the same size as another file, to compare their contents. If one of them cannot be read (for example locked by another program), it is not compared and is left out of the plan; the output says how many. A locked file whose size is unique is never read, so it is not counted and is planned like any other file; if it is still locked when the plan is applied, it may be logged as `FAILED`.
5. Verify: no loose files left at the top level, folder counts match the plan, and the Recycle Bin count matches. Report every `FAILED` or `SKIPPED` entry in the log to the user.
6. Undo: `organize-undo.ps1 -Log <log> -Apply`. If any item does not make it back to its original location (failed, not found, or something with the same name is already there), the exit code is 1; tell the user which items those are.

### 5. Hardware and software health check

1. Run `health-check.ps1`. It produces findings (critical / warning / info), each with a recommendation.
2. If the user asks you to "look at Task Manager", you can open it with computer use and take a screenshot. **Note:** on an administrator account, Task Manager runs elevated, and Windows UIPI blocks computer use clicks and key presses, so you can only see the default view. Fall back to the performance counters (already built into `health-check.ps1`) and tell the user why. Do not try to work around it.
3. If total CPU is high but the top entries in Task Manager are all low, the load is spread across many small processes. Check `cpu.topProcesses` (grouped by program name) and `duplicateProcesses` (the same command line started 4 or more times) in `health.json`.
4. See [references/health-check-guide.md](references/health-check-guide.md) for how to interpret results and common false alarms.
5. For memory problems (commit nearly full, little available memory, a sluggish PC), run `scan-memory.ps1`. `health-check.ps1` reuses a `memory.json` from the last 30 minutes, or runs a quick pass without sampling (no leak detection). Walk the user through the `findings` in order: who, how much, why it is a problem, what to do, and what the user needs to do. Always label freeable amounts as estimates.
6. **Before ending any process** (including orphans and leftover bash / node / python): confirm whose it is and whether anyone is using it. AI agent sessions (Claude, Codex, Gemini and so on), dev servers and editors may be in use by the user or another agent; `scan-memory.ps1` marks them "someone may be using it". Show the user the command line, start time and likely source and let the user decide and end it themselves; never end processes for the user, and never run `wsl --shutdown` or change `.wslconfig` or page file settings.

### 6. HTML report

```powershell
powershell -ExecutionPolicy Bypass -File scripts/windows/build-report.ps1 -SessionDir $S
```

This produces `report.html`: a single file that works fully offline and supports dark mode and printing. Its language follows the rules in "Language" above (normally the session language). It contains:

1. Summary: free space on each drive at the start and now, space freed according to the log, number of actions, number of health findings.
2. Cleanup and change log: time, command, measured space freed, result, how to undo, and detail file for each entry.
3. Skipped and pending items.
4. Health check findings and key figures.
5. Where organized files went.
6. Scan summary (including items found by general rules, and the git repositories found, with the note that the tool did not check them with git).
7. Traceability: what each log file is for and its SHA256, plus every way to undo.

Open the report in a browser to confirm it renders correctly, then give the user its path. The report contains local paths and file names; remind the user to review it before sharing.

### 7. Final summary

In the user's language, explain:

- What was done (commands, files) and how much each freed (measured).
- Why it was done that way; which estimates differed from the actual results, and why.
- What was not done, was skipped, or needs the user to handle it (with steps).
- Where the report and log files are, and how to undo.

## References

- [references/safety-rules.md](references/safety-rules.md): confirmation checkpoints and things never to do
- [references/cleanup-catalog.md](references/cleanup-catalog.md): risk, method, and pitfalls for each cleanup location
- [references/health-check-guide.md](references/health-check-guide.md): how to read health check results
- [references/powershell-pitfalls.md](references/powershell-pitfalls.md): pitfalls when writing and running the scripts
- [references/prior-art.md](references/prior-art.md): open-source projects and official docs consulted
