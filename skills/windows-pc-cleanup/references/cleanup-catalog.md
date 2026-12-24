English | [繁體中文](zh-TW/cleanup-catalog.md)

# Cleanup Location Catalog

Risk levels: **A** = cache / temp, rebuilds automatically after deletion; **B** = needs the user's judgment; **C** = needs administrator rights or can only be done by the user.

| Location | Level | Recommended method | Notes |
|---|---|---|---|
| Files in `%TEMP%` older than 7 days | A | `clean-old-files.ps1 -OlderThanDays 7 -ExcludeTopLevel claude` | Exclude temp folders of tools still in use (e.g. Claude Code's `Temp\claude`); locked files are skipped automatically |
| `%TEMP%\claude` | B | Delete only subfolders of sessions that have ended | Running sessions write here; if unsure, leave it alone. **Permanent deletion: confirm separately and state that it cannot be undone** |
| Installer temp folders (e.g. random folders created by the Visual Studio installer) | B | Clean after the installation finishes | A modification time of today usually means it is still in use |
| Chrome / Edge / Brave cache, Code Cache (every profile: `Default`, `Profile 1`, ...) | A | `clear-folder.ps1` after closing the browser | Skip if the browser is running. Only profile folder names are used, never profile display names (they can be the user's real name) |
| Firefox `cache2` (`%LOCALAPPDATA%\Mozilla\Firefox\Profiles\*`) | A | `clear-folder.ps1` after closing Firefox | Only the Local profile cache; the Roaming profile (bookmarks, passwords) is never touched |
| Slack `Cache`, `Code Cache` (`%APPDATA%\Slack`, or `Packages\com.tinyspeck.slackdesktop_*\LocalCache\Roaming\Slack` for the Store version) | A | Official: Help > Troubleshooting > Clear Cache and Restart in Slack; or `clear-folder.ps1` after closing Slack | Slack documents the data folders but not the cache subfolders |
| Spotify `%LOCALAPPDATA%\Spotify\Storage` (Store version: `Packages\SpotifyAB.SpotifyMusic_*\LocalCache\Spotify\Data`) | B | Only through Spotify: Settings > Storage > Clear cache | The folder may also hold downloaded songs; never delete it directly. The paths come from community sources, Spotify does not document them |
| Zoom `%APPDATA%\Zoom\data` | B | Do not clean | Holds settings, sign-in data and local chat history (encrypted database); Zoom documents no user-facing way to clear it. `Zoom\logs` is just logs (A) |
| Steam shader cache `steamapps\shadercache` (every library) | A | `clear-folder.ps1` after closing Steam and games | Games re-download or recompile shaders and may stutter the first time. Shader Pre-Caching can be turned off in Steam settings |
| Cargo `registry` (`%CARGO_HOME%` or `~\.cargo`) | A (manual) | Since Cargo 1.88, downloads unused for 3 months are removed automatically. To clean now, close cargo/rustc and delete `registry\cache` and `registry\src` | `cargo clean gc` is still unstable. Do not delete `bin`. Offline builds fail until crates are re-downloaded |
| Go build cache and module cache (`go env GOCACHE`, `go env GOMODCACHE`) | A | `go clean -cache`, `go clean -modcache` | Module cache files are read-only; use the command instead of deleting |
| Maven `~\.m2\repository` | B | `mvn dependency:purge-local-repository` inside a project | Deleting the whole folder also loses artifacts installed only locally with `mvn install` |
| pnpm store (`pnpm store path`) | A | `pnpm store prune` | Removes only packages no project references |
| New Teams cache `Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams` | A | `clear-folder.ps1` after closing Teams | The reset method Microsoft recommends; the user may need to sign in again |
| VS Code `Cache`, `CachedData` | A | Clean after closing VS Code | `workspaceStorage` holds workspace state; cleaning it is not recommended |
| Hugging Face `~/.cache/huggingface` | A | `clear-folder.ps1` | Models will be re-downloaded when needed, which can be large |
| conda `pkgs` | A | `conda clean --all -y` | **Packages are often shared with environments via hard links**, so the folder size overstates what will be freed; go by the measured disk space before and after |
| Old conda environments | B | `conda env remove -n <name>` | List each environment's size and last modified date and let the user choose. **Permanent deletion: confirm separately**; suggest `conda env export -n <name> > <name>.yml` first to keep a list for rebuilding |
| npm / pip / uv / pnpm / yarn caches | A | Official commands (see [SKILL.md](../SKILL.md)) | `scan-cleanup-targets.ps1` asks each tool for its real location (`npm config get cache`, `pip cache dir`, `uv cache dir`, `pnpm store path`, `yarn cache dir`); it may be configured on another drive. If a command is missing or fails, the default location is shown |
| Docker | A/B | `docker builder prune -f` (A); `docker image prune -a` (B: permanently deletes unused images, confirm separately; they must be pulled or rebuilt when needed) | `docker_data.vhdx` does not shrink right away; compact it in Docker Desktop or with `Optimize-VHD` (needs admin) |
| WSL virtual disk `ext4.vhdx` | C | After `wsl --shutdown`, compact with `Optimize-VHD` or diskpart | Compare internal usage from `wsl -- df -h /` with the vhdx size first; if the gap is small, it is not worth it |
| VirtualBox VMs | B | `VBoxManage unregistervm <name> --delete` | Permanent deletion. Use `showvminfo` first to check the OS, last use, and shared folders, to help the user remember what it was for |
| Android emulators (BlueStacks, LDPlayer, etc.) | B | Official uninstaller | Apps and data inside the emulator are deleted too; BlueStacks also has BlueStacks Services, which must be removed separately |
| Games | B | Remove via the launcher (Steam, Battle.net, Riot Client) or the registered `UninstallString` | After removing VALORANT, the Riot Vanguard anti-cheat driver is still installed; ask about it separately |
| Installers, duplicates, and already-extracted archives in Downloads | B | `organize-plan.ps1` → confirm → `organize-apply.ps1` | Sent to the Recycle Bin; VPN and certificate installers are kept by default |
| Recycle Bin | B | `Clear-RecycleBin -Force` | Permanent deletion; confirm separately |
| Windows Update cache, `C:\Windows\Temp` | C | Settings > System > Storage > Temporary files | Needs administrator rights |

## System items (category C, from `scan-system-items.ps1`)

None of these can be cleaned by the skill or the desktop app. Report the size, explain the official method and the side effects, and let the user do it. `Status` tells how reliable the number is: `ok` (measured or reported by Windows), `partial` (some folders unreadable, lower bound), `needs-admin` (follow `AdminSteps`), `absent`.

| Item | Official method | Notes and common mistakes |
|---|---|---|
| `Windows.old` | Settings > System > Storage > Temporary files > "Previous version of Windows"; or Disk Cleanup > Clean up system files | Removed automatically 10 days after an upgrade. Once deleted you cannot roll back. Never delete the folder by hand |
| `$WINDOWS.~BT`, `$WINDOWS.~WS` | Settings > System > Storage > Temporary files ("Temporary Windows installation files", "Windows upgrade log files"); or Disk Cleanup | Upgrade working folders. Do not clean while an upgrade is pending a restart. The cleanup option names come from third-party guides, not Microsoft documentation |
| `hiberfil.sys` | Administrator runs `powercfg /h off` (removes hibernation **and Fast Startup**), or `powercfg /h /type reduced` (keeps Fast Startup only) | Do not delete the file directly. Reported size comes from the directory listing because the file is locked |
| `pagefile.sys`, `swapfile.sys` | Do not delete. If needed: System Properties > Advanced > Performance Settings > Advanced > Virtual memory | Listed for reference; excluded from the "user can handle" total |
| Restore points / shadow copies | System Properties > System Protection > Configure > Max Usage (or "Delete"); Disk Cleanup > More Options > System Restore and Shadow Copies | Usage needs admin (`vssadmin list shadowstorage`). Keep at least the latest restore point |
| WinSxS component store | Settings > Storage > Temporary files > "Windows Update Cleanup"; or administrator runs `Dism.exe /Online /Cleanup-Image /StartComponentCleanup` | The size shown by File Explorer or folder walks is overstated because of hard links shared with Windows; trust "Actual Size of Component Store" from `Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore` (admin). Never delete files in WinSxS |
| Delivery Optimization cache | Settings > Storage > Temporary files > "Delivery Optimization Files"; or Disk Cleanup | Size comes from `Get-DeliveryOptimizationPerfSnap` (`CacheSizeBytes`). Windows trims it automatically |
| Windows Error Reporting (`ProgramData\Microsoft\Windows\WER`, `%LOCALAPPDATA%\Microsoft\Windows\WER`) | Settings > Storage > Temporary files, or Disk Cleanup ("error reports" items) | Keep them while troubleshooting a crashing program. Item names come from third-party guides |
| `Minidump`, `MEMORY.DMP` | Disk Cleanup > Clean up system files ("System error memory dump files", "System error minidump files") | Needed to diagnose blue screens; keep them if blue screens are being investigated. Reading Minidump needs admin |
| Thumbnail cache `thumbcache_*.db` | Disk Cleanup "Thumbnails" (or Settings > Storage > Temporary files) | Locked while File Explorer runs; thumbnails are rebuilt when folders are browsed |

Sources for the official methods: [Compact OS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/compact-os), [Playwright browsers](https://playwright.dev/docs/browsers), [JetBrains IDE directories](https://www.jetbrains.com/help/idea/directories-used-by-the-ide-to-store-settings-caches-plugins-and-logs.html), [Ollama CLI](https://docs.ollama.com/cli), [Delete previous version of Windows](https://support.microsoft.com/en-us/windows/delete-your-previous-version-of-windows-f8b26680-e083-c710-b757-7567d69dbb74), [Disable and re-enable hibernation](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/disable-and-re-enable-hibernation), [powercfg options](https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/powercfg-command-line-options), [Determine the actual size of WinSxS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/determine-the-actual-size-of-the-winsxs-folder), [Clean up WinSxS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/clean-up-the-winsxs-folder), [Delivery Optimization monitoring](https://learn.microsoft.com/en-us/windows/deployment/do/waas-delivery-optimization-monitor), [System protection](https://support.microsoft.com/windows/system-protection-e9126e6e-fa64-4f5f-874d-9db90e57645a), [Disk Cleanup](https://support.microsoft.com/en-us/kb/4026616).

## Found by general rules (`scan-app-data.ps1`)

The skill does not need to know every app. It finds space by patterns that hold across apps, then adds the app's own method when the app is known.

| Rule | What it finds | Level | Method |
|---|---|---|---|
| Engine cache names | `Code Cache`, `GPUCache`, `GrShaderCache`, `ShaderCache`, `DawnCache`, `D3DSCache`, `DXCache`, `GLCache`, `NV_Cache`, `VkCache`, `cache2` anywhere in `AppData` (Electron and Chromium apps, browsers, GPU drivers) | A | Close the owning app (`RunningApps`), then `clear-folder.ps1`; rebuilt automatically |
| Generic cache names | `Cache`, `Caches`, `CachedData`, `cache-v2`, Service Worker `CacheStorage` | B | Usually safe, but a few apps keep offline content there; check the app first |
| `~\.cache\<tool>` | XDG-style tool caches (pip, Hugging Face, uv, ...) | B | Prefer the tool's own clean command |
| Old versions | Folders in the same place that differ only by a version number; the newest is kept, older ones are listed only if no file changed in 90 days (`-UnusedDays`) | B | Prefer the app's own removal (see below); otherwise delete after confirming the old version is not used |
| Large data | Dot folders in the user folder over 500 MB, `AppData` folders over 1 GB, with the share untouched for 90 days | B | Listed for the user's judgment only; model stores and SDKs must be cleaned with their own tools |
| Project artifacts (`scan-git-projects.ps1`) | `node_modules`, `target`, `build`, `bin`/`obj`, `.venv`, `__pycache__`, `vendor`, Unity `Library`, `.terraform`, ... identified only by the folder name together with the project file next to it; `.gitignore` is not checked, because the scan never runs git | B | Listed with sizes only. The user checks with git (`git status --ignored`) that the folder is ignored and deletes it themselves; rebuild with the project's install or build command |

Known apps and their official methods (shown in `Hint`):

| App | Location | Official method |
|---|---|---|
| Playwright browsers | `%LOCALAPPDATA%\ms-playwright` | `npx playwright uninstall` removes the browsers of the current install, `--all` removes them for every install; Playwright also deletes a browser version once no installation needs it |
| JetBrains IDEs | `%APPDATA%\JetBrains\<product><version>` (settings), `%LOCALAPPDATA%\JetBrains\<product><version>` (caches) | Help > Delete Leftover IDE Directories. When a new major version is installed, caches and logs of old versions not updated for 180 days are removed automatically; settings and plugins folders stay until removed by hand |
| Ollama models | `~\.ollama\models` | `ollama ls`, then `ollama rm <model>`. Do not delete blob files by hand: models share them |
| DirectX / GPU shader caches | `%LOCALAPPDATA%\D3DSCache`, `NVIDIA\DXCache`, `AMD\DxCache` | Disk Cleanup > "DirectX Shader Cache" is the safest; games recompile shaders and may stutter at first |
| Editor extensions | `~\.vscode\extensions`, `~\.cursor\extensions` | Uninstall from the editor's Extensions view |
| Android SDK and emulators | `~\.android`, `%LOCALAPPDATA%\Android\Sdk` | Android Studio Device Manager and SDK Manager |
| Docker | `%LOCALAPPDATA%\Docker` | `docker system df`, then `docker system prune` or Docker Desktop's cleanup |
| LM Studio, Hugging Face | `~\.lmstudio`, `~\.cache\huggingface` | LM Studio's My Models page; `huggingface-cli delete-cache` |

## Compact OS (`scan-system-items.ps1`, item `compact-os`)

A setting, not a file to delete: Windows stores its system files compressed. Microsoft's figures for Windows 10 version 1607 show about 2.75 to 4.75 GB saved. An administrator checks it with `compact.exe /CompactOS:query`, turns it on with `compact.exe /CompactOS:always` and off with `compact.exe /CompactOS:never`. Suggest it only when the system drive is small or nearly full; system files are decompressed when read, which may be slightly slower on old PCs. The skill only reports the state; the query output is in English only, so on other languages the state comes from whether common system files are WOF-compressed (`likely-compact` / `likely-not-compact`).

## Git repositories (`scan-git-projects.ps1`)

**This version never runs git and never reads any file inside `.git`.** The scan lists repositories from the file system only: it enumerates names and reads sizes, attributes and modification times, and follows no junction or symbolic link. It does not read `HEAD`, `config`, `FETCH_HEAD`, refs, the index or the content of a `.git` file. Earlier drafts ran git after checking every settings and pointer file git might read, but each round of review found another way a repository could make git (or PowerShell reading those files) connect to another computer over SMB, possibly sending NTLM credentials, or run commands named in the repository: UNC and device paths in config, alternates and worktree records, files in odd encodings, file symbolic links inside `.git`. A repository may come from someone else, so the scan does not touch it at all.

For each folder that contains `.git` (found within `-MaxDepth` levels), `git-projects.json` lists:

| Field | Meaning |
|---|---|
| `Path` | The repository folder |
| `GitKind` | `dir`: `.git` is a folder (a regular repository). `file`: `.git` is a file (a linked worktree or a submodule; the file is not read, so which repository it belongs to is unknown). `link`: `.git` is a junction or symbolic link, listed as "link, not followed" |
| `Bytes` | Total size: `WorkBytes` (the files outside `.git` and artifacts) + `GitBytes` (the `.git` folder, when it is a real folder) + `ArtifactBytes` |
| `Artifacts` | Project artifacts of at least `-MinArtifactMB` (10 MB): folder, kind, size and how to rebuild. Identified by folder name and the project file next to it only; `.gitignore` is not checked. A folder with an artifact name but no matching project file (for example `build` in a project that does not use Gradle) is not an artifact, and the search continues inside it; `node_modules`, `venv`, `__pycache__` and names starting with `.` are the exception and are not searched when they have no project file next to them |
| `LastWrite`, `Recent` | The newest modification time of the files outside `.git`, artifacts and nested repositories, and whether it is within `-RecentDays` (30). This is the file system time, not the last commit |
| `Links` | How many folder junctions / symbolic links are in the repository outside `.git` and artifacts; they are not followed and their targets are not counted. Links inside `.git` or inside an artifact, and file symbolic links, are not part of this number (they are not followed either) |
| `ArtifactsTruncated` | `true` when the repository has too many folders and the artifact search stopped early; artifacts that were not found still count toward `WorkBytes` |
| `Nested` | Other repositories inside this folder (for example `.claude\worktrees\<name>` or submodules); each is listed separately and not counted twice |

There is no `keep` / `removable` verdict. Whether a repository has uncommitted, untracked or stashed changes, or commits that are not pushed, is unknown to the tool, and the text and HTML outputs say so: "this tool does not run git; check yourself whether it is pushed". The user checks in the repository themselves, for example with `git status`, `git stash list`, `git log --branches --not --remotes` (after `git fetch` if they trust the repository), and `git status --ignored` for artifacts. Do not run git inside a repository of unknown origin: its settings can make git run a program it names (for example `core.fsmonitor`). No script deletes a repository, a worktree or an artifact in this version; the user deletes what they decide to delete (`git worktree remove` for a worktree, the Recycle Bin for a whole repository).

**Where the scan looks.** By default the scan looks only in common developer folders: `source`, `repos`, `Code`, `Projects`, `dev` and `GitHub` in the user folder, `Documents\GitHub`, and `Code`, `src`, `repos`, `Projects`, `dev` and `GitHub` at the root of each local fixed drive (searched up to `-MaxDepth` levels deep). While looking for repositories it never enters `Downloads`, `Desktop`, OneDrive (including business folders named `OneDrive - <organization>`), temp folders or `AppData`, at any depth. This applies to finding repositories only: once a repository is found, every folder inside it counts toward its size, including ones with these names. A default folder that is inside one of these (for example `Documents` redirected into OneDrive) is skipped and listed. `-Roots` scans other places instead (the same names below it are still skipped); each root must be on a local fixed drive, and no junction or symbolic link on its path may point to a network, removable or `subst`-to-network drive, otherwise it is skipped (`not-local`). Do not point `-Roots` at `Downloads` or other places with files of unknown origin. The JSON (`scope`) and the text output list the folders actually scanned and the ones skipped.

## Installed programs (`scan-installed-apps.ps1`)

- Sizes: `FolderBytes` is the measured install folder (no AppData data); `EstimatedBytes` is the installer's own estimate and is often wrong. When `SharesFolderWith` or `InsideFolderOf` is set (Office components, games inside the Steam folder), do not add sizes together.
- Last used: UserAssist (no admin) only records launches from Start, the desktop or File Explorer for the current user; Prefetch (admin) records every run but keeps only recent entries; `FolderLastWrite` is when the program or its updater last wrote there. "No record" does not mean "never used".
- Removal is always the user's choice through Settings > Apps > Installed apps or the official uninstaller. Store apps are not in this list.

## Build artifacts and AI workspaces (`scan-dev-artifacts.ps1`)

Never cleaned automatically (not in the `clear-folder` / `clean-old-files` allow list). Items marked `InUse` must not be touched. Every item in `dev-artifacts.json` carries `Method` and `CheckBefore`. Build artifacts inside git repositories are listed too (`InGitRepo`, `GitRepo`); when `scan-git-projects.ps1` also lists the same path, `build-report.ps1` shows it once (in the Git repositories table) and counts it once. Program-managed locations (`AppData` other than temp, `~\.vscode`, `~\.codex`, `~\go` and so on) are not listed, except artifacts inside a git repository found there (for example a Codex worktree): those are listed with `Extra.toolManagedLocation`, at least risk B. Such a repository may be another program's or plugin's own git clone, and that program may need to be reinstalled after it is deleted, so make sure the program is not using it before deleting. A `-Roots` entry that does not exist is listed in `skippedPaths` (`Code` = `missing`). Neither script runs git or opens files inside `.git`; whether work is pushed is checked by the user.

| Item | Level | Recommended method | Notes |
|---|---|---|---|
| Rust `target` (next to `Cargo.toml`, or containing `CACHEDIR.TAG` / `.rustc_info.json`) | A | `cargo clean` in the project, or delete it with cargo, rust-analyzer and the IDE closed | Each git worktree and experiment folder gets its own multi-GB `target`; a shared `CARGO_TARGET_DIR` avoids that (projects then share one build lock). Check `target\release` for binaries you still need |
| `node_modules` (outermost only) | A with a lockfile, otherwise B | Delete, then `npm ci` / `pnpm install` / `yarn install` | Without a lockfile the rebuild may get different versions. `node_modules` inside AppData, `~\.vscode` and similar program folders belong to programs and are not listed; neither are ones without a `package.json` next to them (e.g. a Node.js install folder) or inside an Electron app's `resources\app`. pnpm `node_modules` are mostly hard links into the global store, so the listed size overstates what is freed |
| Python `.venv` / `venv` (has `pyvenv.cfg`) | B | `pip freeze > requirements.txt` first, then delete; rebuild with `python -m venv` | Without a requirements or lock file the same versions may not be restorable |
| `__pycache__`, `.pytest_cache`, `.mypy_cache` | A | Delete | Recreated on the next run |
| `.next`, `.nuxt`, `.turbo` (next to `package.json`), project `.gradle` | A | Delete with the dev server / Gradle daemon stopped (`gradlew --stop`) | The next build is slower |
| Other folders marked as a cache (`CACHEDIR.TAG` inside, e.g. a shared `CARGO_TARGET_DIR`) | B | Delete with the tool that created it closed | `CACHEDIR.TAG` only says the folder can be recreated; it may be shared by several projects, so check which tool uses it first |
| `build`, `dist` (next to a project file) | B | Delete after checking for releases or installers you need | Folders with these names without a project file are never listed |
| Other project artifacts (`Kind` = `project-artifact`, kind in `Extra.artifactKind`): .NET `bin` / `obj`, Maven `target`, Unity `Library` / `Temp`, Flutter `build`, `.dart_tool`, `.svelte-kit`, `.angular`, `.parcel-cache`, `.tox`, Zig, Elixir, Haskell, PHP `vendor`, Unreal, `.terraform` | B | Delete once you are sure the folder is generated; recreate it with the command in `Method` | Uses the same rules as `scan-git-projects.ps1` (`PccArtifactRules` in `common.ps1`): the folder name plus a project file next to it. `.gitignore` is not checked, so make sure nothing in it was placed by hand or committed (PHP `vendor` is sometimes committed) |
| Claude Code temp sessions (`%TEMP%\claude\<project>\<session id>`) | B | Delete one ended session folder at a time | Title and project come from `customTitle` / `aiTitle` and `cwd` in `~\.claude\projects\<project>\<session id>.jsonl`. A session counts as in use if a process references it or its temp or transcript was written recently. If `Extra.containsGitRepos` is not empty (normal repositories, worktrees, bare repositories, or `.git` links), the user confirms each repository is pushed before deleting (local-only commits are lost; the scan never runs git); the user removes worktrees with `git worktree remove` first (uncommitted changes are lost). If `Extra.unreadableDirs` is above 0, it is not certain the folder holds no repository |
| Codex tasks (`Documents\Codex\<date>\<task>`) | B | Delete the task folder after moving anything needed from `outputs` | `work` often holds large intermediate images. Sizes are actual allocation (sparse images count only allocated space). Same `Extra.containsGitRepos` rule as above |
| Claude / ChatGPT / Codex Store-app caches (`Packages\<app>\LocalCache\...\Cache`, `Code Cache`, `GPUCache`, ...) | A | Close the app, then delete the cache contents | Only folders that actually exist and are at least 50 MB are listed. If `scan-app-data.ps1` is available it finds the same caches under `AppData\Roaming` / `AppData\Local`; otherwise this script also checks `AppData\Roaming\Claude`, `ChatGPT` and `Cursor` |
| Large images and archives (`.img`, `.iso`, `.vhd(x)`, `.vmdk`, `.qcow2`, `.wim`, `.zip` / `.7z` ≥ 1 GB) | B | Delete or move to an external drive once no longer needed | Size is the actual allocation (`GetCompressedFileSizeW`); a sparse image's nominal size is in `Extra.nominalBytes`. WSL (including its swap file), Docker, Hyper-V, Windows container, Claude desktop VM, attached and exclusively opened virtual disks are listed in `excludedImages` and must not be deleted. Usually too big for the Recycle Bin: **permanent deletion, confirm separately** |

## Known pitfalls

- **Junctions / symbolic links**: users often move large folders to drive D and leave a junction on drive C. The size measured through the C: path is actually on D:, and cleaning it frees space on D:. `scan-cleanup-targets.ps1` flags the actual location, and `Get-PccDirStats` does not follow junctions in subfolders.
- **Last access time is unreliable**: scanning itself updates folder access times, so it cannot tell you whether something was used recently. Look at file modification times, program config files, or usage history instead.
- **Concurrent writes offset the gain**: if other programs (AI tools, downloads, builds) keep writing during cleanup, the change in free space will be smaller than what was actually removed. Mention this when reporting.
