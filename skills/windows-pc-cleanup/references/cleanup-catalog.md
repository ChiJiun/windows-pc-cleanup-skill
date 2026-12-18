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
| Project artifacts (`scan-git-projects.ps1`) | `node_modules`, `target`, `build`, `bin`/`obj`, `.venv`, `__pycache__`, `vendor`, Unity `Library`, `.terraform`, ... **only when** the folder name matches the project file next to it, the folder is gitignored and holds no tracked file | B | `clean-project-artifacts.ps1`; rebuild with the project's install or build command |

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

## Git repositories and worktrees (`scan-git-projects.ps1`)

| Verdict | Meaning | What to do |
|---|---|---|
| `keep` | At least one reason in `Reasons` (uncommitted, untracked, stashed, unpushed commits, no remote, ignored files that exist only here such as `.env`, other worktrees depend on it, other repositories inside (including inside ignored folders such as `node_modules`), junctions or symbolic links inside, a branch without an upstream, an upstream ref that is gone, a remote-tracking record older than 30 days or of unknown age, recent activity, ...) | Nothing. Tell the user why |
| `keep-artifacts-ok` | Keep the folder, but gitignored project artifacts in it can be removed | `clean-project-artifacts.ps1` |
| `removable` | Everything is committed and every branch is on its upstream (by the last fetch), nothing exists only here, no recent activity | A linked worktree: `remove-worktree.ps1` (keeps the branch). A main folder: the user deletes it themselves after reading the reasons; no script deletes a repository |
| `prune` | A worktree whose folder is already gone; only git's record remains | `remove-worktree.ps1 -Repo <repository> -Prune` |

"Pushed" means every commit of a branch is on its upstream's local remote-tracking ref (for example `refs/remotes/origin/main`), and the commits of the checked-out branch are on some remote-tracking ref. **The scan never goes online**: it runs no `fetch`, `ls-remote` or other remote command, so the answer is only as fresh as the last fetch or push. Each branch's `UpstreamUpdated` and the repository's `LastFetch` are the newer of the modification times of `FETCH_HEAD` and that ref's reflog (`.git/logs/refs/remotes/...`), or empty when unknown; `remoteData.note` in the JSON and the text output say the result is based on the last fetch and may be out of date. A main folder is `keep` when any branch has no upstream (`no-upstream`), its upstream ref no longer exists (`upstream-gone`), or the record is older than `-MaxRemoteAgeDays` (default 30 days) or of unknown age (`remote-stale`); the user can run `git fetch` in that repository themselves and scan again. Limitation: a branch deleted on the remote (for example after a squash merge) still counts as pushed until a fetch with `--prune` removes its remote-tracking ref.

**Commands from a repository's own config are not run.** A repository folder may come from someone else (for example a downloaded zip with its `.git`), and git runs commands named in its config. Every git call turns off `core.fsmonitor`, hooks (`core.hooksPath` points at a folder that does not exist), `log.showSignature` and `core.askPass`, allows no transport at all (`protocol.allow=never`, plus `never` for `file`, `git`, `ssh`, `http`, `https` and `ext`; this also blocks remote helpers), sets `GIT_OPTIONAL_LOCKS=0` and `GIT_NO_LAZY_FETCH=1` (a partial clone does not download missing objects; git 2.44 or later), and turns off automatic gc / maintenance. Before `git status` and `git worktree remove`, `filter.<name>.clean` / `smudge` / `process` from the repository's own config (scope `local` / `worktree`, including files it includes) are replaced with the value from the system / global config (for example Git LFS), or with an empty value that runs nothing. `git status` compares submodules only by their recorded commit (`--ignore-submodules=dirty`, so a staged submodule pointer change still counts) and does not run inside them; a checked-out submodule is checked as its own repository and keeps its parent `keep`.

Not overridden, because no command this tool runs uses them: `credential.helper`, `core.sshCommand`, `core.gitProxy`, `remote.<name>.uploadpack` / `receivepack` and `remote.<name>.vcs` (only network commands such as fetch, ls-remote and push use them, and this tool runs none; note that `remote.<name>.vcs` can name a program by a relative path, which runs a file inside the repository, so do not run network commands in a repository you do not trust either), `diff.external`, `diff.<driver>.textconv`, `core.pager` (output is never a terminal), `core.editor`, `gpg.program` (signature verification is off), merge drivers. This needs git 2.26 or later (`git config --show-scope`); with older git the status check fails and the folder is `keep`. It protects against commands named in config, not against bugs in git itself.

`remove-worktree.ps1` also refuses a worktree that contains junctions or symbolic links (Git for Windows follows junctions when it deletes a worktree), another repository (`.git` at any depth, including inside ignored folders), or cloud-only files. Its preview lists every git-ignored item that is deleted with the worktree, including folders treated as rebuildable (`logs`, `out`, `tmp`, `dist`, `.idea`, `.vs`, ...), with sizes.

## Installed programs (`scan-installed-apps.ps1`)

- Sizes: `FolderBytes` is the measured install folder (no AppData data); `EstimatedBytes` is the installer's own estimate and is often wrong. When `SharesFolderWith` or `InsideFolderOf` is set (Office components, games inside the Steam folder), do not add sizes together.
- Last used: UserAssist (no admin) only records launches from Start, the desktop or File Explorer for the current user; Prefetch (admin) records every run but keeps only recent entries; `FolderLastWrite` is when the program or its updater last wrote there. "No record" does not mean "never used".
- Removal is always the user's choice through Settings > Apps > Installed apps or the official uninstaller. Store apps are not in this list.

## Known pitfalls

- **Junctions / symbolic links**: users often move large folders to drive D and leave a junction on drive C. The size measured through the C: path is actually on D:, and cleaning it frees space on D:. `scan-cleanup-targets.ps1` flags the actual location, and `Get-PccDirStats` does not follow junctions in subfolders.
- **Last access time is unreliable**: scanning itself updates folder access times, so it cannot tell you whether something was used recently. Look at file modification times, program config files, or usage history instead.
- **Concurrent writes offset the gain**: if other programs (AI tools, downloads, builds) keep writing during cleanup, the change in free space will be smaller than what was actually removed. Mention this when reporting.
