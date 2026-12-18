[English](../cleanup-catalog.md) | 繁體中文

# 清理位置目錄

風險等級：**A** = 快取／暫存，刪除後會自動重建；**B** = 需要使用者判斷；**C** = 需要系統管理員或只能使用者自己做。

| 位置 | 等級 | 建議方法 | 注意事項 |
|---|---|---|---|
| `%TEMP%` 超過 7 天的檔案 | A | `clean-old-files.ps1 -OlderThanDays 7 -ExcludeTopLevel claude` | 排除仍在使用的工具暫存（例如 Claude Code 的 `Temp\claude`）；被占用的檔案會自動略過 |
| `%TEMP%\claude` | B | 只刪已結束 session 的子資料夾 | 正在執行的 session 在這裡寫入；不確定就不要動。**永久刪除，要單獨確認並明講無法復原** |
| 安裝程式暫存（例如 Visual Studio 安裝時的隨機資料夾） | B | 等安裝完成再清 | 修改時間是今天的通常代表還在用 |
| Chrome／Edge／Brave 快取、Code Cache（每個設定檔：`Default`、`Profile 1`…） | A | 關閉瀏覽器後 `clear-folder.ps1` | 瀏覽器執行中就跳過。只用設定檔資料夾名稱，不讀設定檔顯示名稱（可能是使用者的真實姓名） |
| Firefox `cache2`（`%LOCALAPPDATA%\Mozilla\Firefox\Profiles\*`） | A | 關閉 Firefox 後 `clear-folder.ps1` | 只清 Local 設定檔的快取；Roaming 設定檔（書籤、密碼）絕對不碰 |
| Slack `Cache`、`Code Cache`（`%APPDATA%\Slack`，Microsoft Store 版在 `Packages\com.tinyspeck.slackdesktop_*\LocalCache\Roaming\Slack`） | A | 官方做法：Slack 的「說明 > 疑難排解 > 清除快取並重新啟動」；或關閉 Slack 後 `clear-folder.ps1` | Slack 官方只說明資料資料夾位置，沒有列出快取子資料夾 |
| Spotify `%LOCALAPPDATA%\Spotify\Storage`（Microsoft Store 版：`Packages\SpotifyAB.SpotifyMusic_*\LocalCache\Spotify\Data`） | B | 只能用 Spotify 內建：設定 > 儲存空間 > 清除快取 | 資料夾裡也可能有離線下載的歌曲，不要直接刪。路徑來自社群資料，Spotify 官方沒有公布 |
| Zoom `%APPDATA%\Zoom\data` | B | 不建議清理 | 放設定、登入資訊與本機聊天紀錄（加密資料庫），Zoom 沒有公布給一般使用者的清除方式。`Zoom\logs` 只是紀錄檔（A） |
| Steam 著色器快取 `steamapps\shadercache`（每個遊戲庫） | A | 關閉 Steam 與遊戲後 `clear-folder.ps1` | 遊戲會重新下載或編譯著色器，第一次開啟可能卡頓。Steam 設定裡可以關閉「著色器預先快取」 |
| Cargo `registry`（`%CARGO_HOME%` 或 `~\.cargo`） | A（手動） | Cargo 1.88 起會自動清掉 3 個月沒用的下載。要立即清理：關閉 cargo／rustc 後刪除 `registry\cache` 與 `registry\src` | `cargo clean gc` 仍是不穩定功能。不要刪 `bin`。重新下載前無法離線建置 |
| Go 建置快取與模組快取（`go env GOCACHE`、`go env GOMODCACHE`） | A | `go clean -cache`、`go clean -modcache` | 模組快取的檔案是唯讀的，要用指令清，不要直接刪 |
| Maven `~\.m2\repository` | B | 在專案中執行 `mvn dependency:purge-local-repository` | 整個刪除時，只用 `mvn install` 安裝在本機的套件會一起消失 |
| pnpm store（`pnpm store path`） | A | `pnpm store prune` | 只移除沒有專案參照的套件 |
| 新版 Teams 快取 `Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams` | A | 關閉 Teams 後 `clear-folder.ps1` | 微軟官方建議的重設方式；可能需要重新登入 |
| VS Code `Cache`、`CachedData` | A | 關閉 VS Code 後清 | `workspaceStorage` 存有工作區狀態，不建議清 |
| Hugging Face `~/.cache/huggingface` | A | `clear-folder.ps1` | 之後用到模型會重新下載，可能很大 |
| conda `pkgs` | A | `conda clean --all -y` | **套件常以硬連結與環境共用**，資料夾大小會高估實際釋放量；以前後磁碟空間實測為準 |
| conda 舊環境 | B | `conda env remove -n <名稱>` | 列出各環境大小與最後修改日期讓使用者選。**永久刪除，要單獨確認**；建議先 `conda env export -n <名稱> > <名稱>.yml` 留下重建用的清單 |
| npm / pip / uv / pnpm / yarn 快取 | A | 官方指令（見 [SKILL.zh-TW.md](../../SKILL.zh-TW.md)） | `scan-cleanup-targets.ps1` 會用各工具自己的指令查實際位置（`npm config get cache`、`pip cache dir`、`uv cache dir`、`pnpm store path`、`yarn cache dir`），可能被設定到其他磁碟；指令不存在或失敗時顯示預設位置 |
| Docker | A/B | `docker builder prune -f`（A）；`docker image prune -a`（B，永久刪除未使用的映像，要單獨確認；需要時得重新 pull 或 build） | 清完 `docker_data.vhdx` 檔案大小不會馬上變小，要在 Docker Desktop 內或用 `Optimize-VHD`（需系統管理員）壓縮 |
| WSL 虛擬硬碟 `ext4.vhdx` | C | `wsl --shutdown` 後用 `Optimize-VHD` 或 diskpart 壓縮 | 先用 `wsl -- df -h /` 比較內部用量與 vhdx 大小，差距小就不值得做 |
| VirtualBox 虛擬機 | B | `VBoxManage unregistervm <名稱> --delete` | 永久刪除。先用 `showvminfo` 看作業系統、最後使用時間、共享資料夾，協助使用者回想用途 |
| Android 模擬器（BlueStacks、LDPlayer 等） | B | 官方解除安裝程式 | 模擬器內的 App 與資料會一起刪除；BlueStacks 另有 BlueStacks Services 要分開移除 |
| 遊戲 | B | 從啟動器（Steam、Battle.net、Riot Client）或登錄的 `UninstallString` 移除 | 移除 VALORANT 後，Riot Vanguard 反作弊驅動仍在，要另外詢問 |
| Downloads 安裝檔、重複檔、已解壓縮的壓縮檔 | B | `organize-plan.ps1` → 確認 → `organize-apply.ps1` | 送資源回收筒；VPN、憑證類安裝檔預設保留 |
| 資源回收筒 | B | `Clear-RecycleBin -Force` | 永久刪除，單獨確認 |
| Windows Update 快取、`C:\Windows\Temp` | C | 設定 > 系統 > 儲存空間 > 暫存檔案 | 需要系統管理員 |

## 系統層項目（C 類，來自 `scan-system-items.ps1`）

這些都不能由本 skill 或桌面版清理。回報大小、說明官方做法與副作用，讓使用者自己處理。`Status` 代表數字的可靠程度：`ok`（實測或 Windows 回報）、`partial`（有資料夾讀不到，是下限）、`needs-admin`（請依 `AdminSteps` 自己查看）、`absent`（不存在）。

| 項目 | 官方做法 | 注意事項與常見誤判 |
|---|---|---|
| `Windows.old` | 設定 > 系統 > 儲存空間 > 暫存檔案 >「先前的 Windows 安裝」；或磁碟清理 > 清理系統檔 | 升級 10 天後會自動刪除。刪除後就不能退回前一版。不要手動刪資料夾 |
| `$WINDOWS.~BT`、`$WINDOWS.~WS` | 設定 > 系統 > 儲存空間 > 暫存檔案（「暫存 Windows 安裝檔案」「Windows 升級記錄檔」）；或磁碟清理 | 升級用的工作資料夾。升級等待重新開機時不要清。清理選項名稱來自第三方說明，微軟官方文件沒有列出 |
| `hiberfil.sys` | 系統管理員執行 `powercfg /h off`（移除休眠**也會停用快速啟動**），或 `powercfg /h /type reduced`（只保留快速啟動） | 不要直接刪檔。檔案被鎖住，大小是從目錄列舉取得 |
| `pagefile.sys`、`swapfile.sys` | 不要刪。真的要調整：系統內容 > 進階 > 效能 設定 > 進階 > 虛擬記憶體 | 只列出供參考，不算進「使用者可處理」的合計 |
| 系統還原點／陰影複製 | 系統內容 > 系統保護 > 設定 > 最大使用量（或「刪除」）；磁碟清理 > 其他選項 > 系統還原與陰影複製 | 用量需要系統管理員才能查（`vssadmin list shadowstorage`）。至少保留最新一個還原點 |
| WinSxS 元件存放區 | 設定 > 儲存空間 > 暫存檔案 >「Windows Update 清理」；或系統管理員執行 `Dism.exe /Online /Cleanup-Image /StartComponentCleanup` | 檔案總管或資料夾走訪看到的大小會因為和 Windows 共用的硬連結而高估；以 `Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore`（需要系統管理員）的「元件存放區的實際大小」為準。絕對不要刪 WinSxS 裡的檔案 |
| 傳遞最佳化快取 | 設定 > 儲存空間 > 暫存檔案 >「傳遞最佳化檔案」；或磁碟清理 | 大小來自 `Get-DeliveryOptimizationPerfSnap` 的 `CacheSizeBytes`。Windows 會自動清 |
| Windows 錯誤報告（`ProgramData\Microsoft\Windows\WER`、`%LOCALAPPDATA%\Microsoft\Windows\WER`） | 設定 > 儲存空間 > 暫存檔案，或磁碟清理（錯誤報告相關項目） | 正在排查程式當機時先保留。項目名稱來自第三方說明 |
| `Minidump`、`MEMORY.DMP` | 磁碟清理 > 清理系統檔（「系統錯誤記憶體傾印檔案」「系統錯誤小型記憶體傾印檔案」） | 找藍色畫面原因要用；正在排查時先保留。讀取 Minidump 需要系統管理員 |
| 縮圖快取 `thumbcache_*.db` | 磁碟清理的「縮圖」（或設定 > 儲存空間 > 暫存檔案） | 檔案總管開著時被鎖住；之後瀏覽資料夾會重新產生 |

官方做法的來源：[刪除先前版本的 Windows](https://support.microsoft.com/en-us/windows/delete-your-previous-version-of-windows-f8b26680-e083-c710-b757-7567d69dbb74)、[停用與重新啟用休眠](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/disable-and-re-enable-hibernation)、[powercfg 選項](https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/powercfg-command-line-options)、[判斷 WinSxS 實際大小](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/determine-the-actual-size-of-the-winsxs-folder)、[清理 WinSxS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/clean-up-the-winsxs-folder)、[傳遞最佳化監視](https://learn.microsoft.com/en-us/windows/deployment/do/waas-delivery-optimization-monitor)、[系統保護](https://support.microsoft.com/windows/system-protection-e9126e6e-fa64-4f5f-874d-9db90e57645a)、[磁碟清理](https://support.microsoft.com/en-us/kb/4026616)。

## 已安裝程式（`scan-installed-apps.ps1`）

- 大小：`FolderBytes` 是安裝資料夾的實測大小（不含 AppData 裡的資料）；`EstimatedBytes` 是安裝程式自己登記的估計值，常常不準。`SharesFolderWith` 或 `InsideFolderOf` 有值時（Office 各元件、Steam 資料夾裡的遊戲），大小不能相加。
- 最後使用：UserAssist（不需管理員）只記錄目前使用者從開始功能表、桌面或檔案總管啟動的程式；Prefetch（需要管理員）記錄所有執行方式但只保留最近的紀錄；`FolderLastWrite` 只是程式或更新程式最後寫入的時間。「無紀錄」不等於「沒用過」。
- 要不要移除一律由使用者決定，用「設定 > 應用程式 > 已安裝的應用程式」或官方解除安裝程式處理。Microsoft Store 應用程式不在這份清單裡。

## 開發產物與 AI 工作區（`scan-dev-artifacts.ps1`）

一律不自動清理（不在 `clear-folder`／`clean-old-files` 的白名單裡）。標示 `InUse` 的項目不能動。`dev-artifacts.json` 每一項都有 `Method`（建議做法）與 `CheckBefore`（刪除前要確認的事）。有 `scan-git-projects.ps1` 時，建置產物只列 git 專案以外的，git 專案與 worktree 裡的由該腳本連同專案狀態一起判斷；沒有該腳本時全部在這裡列出。

| 項目 | 等級 | 建議做法 | 注意事項 |
|---|---|---|---|
| Rust `target`（旁邊有 `Cargo.toml`，或內含 `CACHEDIR.TAG`／`.rustc_info.json`） | A | 在專案執行 `cargo clean`，或關閉 cargo、rust-analyzer 與 IDE 後刪除 | 每個 git worktree、實驗資料夾都會各自產生數 GB 的 `target`；設定共用的 `CARGO_TARGET_DIR` 可以避免（代價是共用同一個建置鎖）。先確認 `target\release` 沒有還要用的執行檔 |
| `node_modules`（只算最外層） | 有 lockfile 為 A，否則 B | 刪除後用 `npm ci`／`pnpm install`／`yarn install` 重建 | 沒有 lockfile 時重建出來的版本可能不同。AppData、`~\.vscode` 等程式資料夾裡的 `node_modules` 是程式的一部分，不會列出；旁邊沒有 `package.json` 的（例如 Node.js 安裝資料夾）或在 Electron 程式 `resources\app` 裡的也不列。pnpm 的 `node_modules` 大多是指向全域 store 的硬連結，列出的大小會高估實際釋放的空間 |
| Python `.venv`／`venv`（有 `pyvenv.cfg`） | B | 先 `pip freeze > requirements.txt` 再刪；用 `python -m venv` 重建 | 沒有 requirements 或 lock 檔時，可能裝不回同樣的版本 |
| `__pycache__`、`.pytest_cache`、`.mypy_cache` | A | 直接刪除 | 下次執行會重建 |
| `.next`、`.nuxt`、`.turbo`（旁邊有 `package.json`）、專案的 `.gradle` | A | 停止 dev server／Gradle daemon（`gradlew --stop`）後刪除 | 下次建置比較慢 |
| `build`、`dist`（旁邊有專案檔） | B | 確認沒有要保留的發行檔或安裝檔後刪除 | 沒有專案檔佐證的同名資料夾一律不列出 |
| Claude Code 暫存 session（`%TEMP%\claude\<專案>\<session id>`） | B | 一次刪一個已結束的 session 資料夾 | 標題與專案取自 `~\.claude\projects\<專案>\<session id>.jsonl` 的 `customTitle`／`aiTitle` 與 `cwd`。有程序指向它，或暫存、對話紀錄最近有寫入，就視為使用中。`Extra.containsGitRepos` 不是空的（一般專案、worktree、bare repo 或 `.git` 是連結），刪除前要確認每個專案都已推送（只在本機的提交刪掉就沒了）；worktree 先用 `git worktree remove` 移除（未提交的變更會遺失）。`Extra.unreadableDirs` 大於 0 時，不能確定裡面沒有 git 專案 |
| Codex 任務（`文件\Codex\<日期>\<任務>`） | B | 把 `outputs` 裡要用的成果搬走後刪除任務資料夾 | `work` 常有大型的中間映像檔。大小是實際佔用（稀疏映像只算實際配置的空間）。`Extra.containsGitRepos` 的規則同上 |
| Claude／ChatGPT／Codex 的 Microsoft Store 版快取（`Packages\<程式>\LocalCache\...\Cache`、`Code Cache`、`GPUCache` 等） | A | 關閉程式後刪除快取內容 | 只列實際存在且至少 50 MB 的資料夾。有 `scan-app-data.ps1` 時，`AppData\Roaming`／`AppData\Local` 裡的同類快取由它找出；沒有時這支腳本也會看 `AppData\Roaming\Claude`、`ChatGPT`、`Cursor` |
| 大型映像與封存（`.img`、`.iso`、`.vhd(x)`、`.vmdk`、`.qcow2`、`.wim`、1 GB 以上的 `.zip`／`.7z`） | B | 確認不再需要後刪除，或搬到外接硬碟 | 大小是實際佔用（`GetCompressedFileSizeW`），稀疏檔的名目大小在 `Extra.nominalBytes`。WSL（含交換檔）、Docker、Hyper-V、Windows 容器、Claude 桌面版虛擬機、掛載中或被獨占開啟的虛擬磁碟列在 `excludedImages`，不能刪。通常大到放不進資源回收筒：**永久刪除，要另外確認** |

## 已知陷阱

- **Junction／符號連結**：使用者常把大資料夾搬到 D 槽，在 C 槽留下 junction。從 C 槽路徑量到的大小其實在 D 槽，清掉釋放的也是 D 槽。`scan-cleanup-targets.ps1` 會標出實際位置，`Get-PccDirStats` 不會跟隨子層 junction。
- **最後存取時間不可靠**：掃描本身會更新資料夾的存取時間，不能用來判斷「最近有沒有在用」。改看檔案的最後修改時間、程式設定檔或使用紀錄。
- **同時寫入抵銷**：清理期間其他程式（AI 工具、下載、編譯）持續寫入時，磁碟可用空間的差值會小於實際清掉的量。報告時要說明。
