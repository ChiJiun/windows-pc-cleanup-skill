English | [繁體中文](zh-TW/prior-art.md)

# Prior Art

Projects reviewed before designing this skill. Only design ideas are noted here; none of their code was copied.

| Project | Type | What we borrowed |
|---|---|---|
| [BleachBit](https://www.bleachbit.org/) | Cross-platform cleaner (GPL) | Listing locations per "cleaner" and offering a preview |
| [WinDirStat](https://github.com/windirstat/windirstat) | Disk usage visualizer (GPL-2.0) | Find the large files and folders first, then let the user decide |
| [FluentCleaner](https://github.com/builtbybel/FluentCleaner) | Windows cleaner using winapp2.ini rules | Defining cleanup locations as data instead of hard-coding them |
| [sifty](https://vortrix5.github.io/sifty/) | Terminal cleaner | Deleting only to the Recycle Bin so every cleanup can be undone |
| macOS cleaner skills (e.g. `macos-cleaner` by daymade and fernandezbaptiste) | Claude Code skills | Interactive analysis and asking for confirmation before deleting |
| [kondo](https://github.com/tbillington/kondo) | Project artifact cleaner (MIT) | Recognizing an artifact folder by its name together with the project file next to it (`node_modules` + `package.json`, `target` + `Cargo.toml`, ...) |
| [npkill](https://github.com/voidcosmos/npkill) | `node_modules` finder (MIT) | Flagging `node_modules` that installed apps need instead of offering them for deletion; here, only gitignored folders inside a git work tree are offered |

Official cleanup docs used for the "known apps" notes: [Playwright: managing browser binaries](https://playwright.dev/docs/browsers), [JetBrains: directories used by the IDE](https://www.jetbrains.com/help/idea/directories-used-by-the-ide-to-store-settings-caches-plugins-and-logs.html), [Ollama CLI reference](https://docs.ollama.com/cli), [Microsoft: Compact OS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/compact-os).

What this skill does differently:

- Focuses on Windows and handles Windows-specific pitfalls such as junctions, hard links, UIPI, and PowerShell 5.1 encoding.
- Combines cleanup, file organization, and hardware/software health checks in one workflow, ending with a traceable HTML report.
- Finds cleanable space by general rules (cache folder names, versioned siblings, gitignore plus project file) rather than a hand-kept list for every app.
- Checks git repositories against their local remote-tracking branches (no fetch or network protocols; looks only in common developer folders by default, never in Downloads, Desktop, OneDrive, temp or AppData; runs git only when every path a repository names is proven to be on a local fixed drive, a whitelist, and skips the rest; shows when that record is from and keeps anything it cannot confirm) before calling anything removable, never runs commands from a repository's own git config, and never deletes a repository by script.
- Every script that changes the computer runs as a dry run by default, and every action is written to `actions.jsonl` along with how to undo it.
