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

官方做法的來源：[Compact OS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/compact-os)、[Playwright 瀏覽器](https://playwright.dev/docs/browsers)、[JetBrains IDE 資料夾](https://www.jetbrains.com/help/idea/directories-used-by-the-ide-to-store-settings-caches-plugins-and-logs.html)、[Ollama CLI](https://docs.ollama.com/cli)、[刪除先前版本的 Windows](https://support.microsoft.com/en-us/windows/delete-your-previous-version-of-windows-f8b26680-e083-c710-b757-7567d69dbb74)、[停用與重新啟用休眠](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/disable-and-re-enable-hibernation)、[powercfg 選項](https://learn.microsoft.com/en-us/windows-hardware/design/device-experiences/powercfg-command-line-options)、[判斷 WinSxS 實際大小](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/determine-the-actual-size-of-the-winsxs-folder)、[清理 WinSxS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/clean-up-the-winsxs-folder)、[傳遞最佳化監視](https://learn.microsoft.com/en-us/windows/deployment/do/waas-delivery-optimization-monitor)、[系統保護](https://support.microsoft.com/windows/system-protection-e9126e6e-fa64-4f5f-874d-9db90e57645a)、[磁碟清理](https://support.microsoft.com/en-us/kb/4026616)。

## 依通則找到的項目（`scan-app-data.ps1`）

本 skill 不需要認得每一個程式。它依各程式共通的規律找空間，遇到已知程式再附上程式自己的清理方式。

| 規則 | 找到什麼 | 等級 | 做法 |
|---|---|---|---|
| 瀏覽器核心與顯示卡快取的名稱 | `AppData` 裡任何位置的 `Code Cache`、`GPUCache`、`GrShaderCache`、`ShaderCache`、`DawnCache`、`D3DSCache`、`DXCache`、`GLCache`、`NV_Cache`、`VkCache`、`cache2`（Electron 與 Chromium 程式、瀏覽器、顯示卡驅動） | A | 關閉擁有它的程式（看 `RunningApps`）後用 `clear-folder.ps1`；會自動重建 |
| 一般的快取名稱 | `Cache`、`Caches`、`CachedData`、`cache-v2`、Service Worker 的 `CacheStorage` | B | 通常可以清，但少數程式會在裡面放離線內容，先確認 |
| `~\.cache\<工具>` | XDG 慣例的工具快取（pip、Hugging Face、uv…） | B | 優先用工具自己的清除指令 |
| 舊版本 | 同一層只差版本號的資料夾；最新的保留，較舊的只有在 90 天（`-UnusedDays`）內沒有任何檔案變動時才列出 | B | 優先用程式自己的移除功能（見下表）；沒有的話確認不再使用舊版後再刪 |
| 大型資料 | 使用者資料夾裡超過 500 MB 的點資料夾、`AppData` 裡超過 1 GB 的資料夾，附上 90 天沒動的比例 | B | 只列出給使用者判斷；模型庫、SDK 要用它們自己的工具清 |
| 專案產物（`scan-git-projects.ps1`） | `node_modules`、`target`、`build`、`bin`／`obj`、`.venv`、`__pycache__`、`vendor`、Unity 的 `Library`、`.terraform`…，**只有**在資料夾名稱與同層的專案檔相符、被 gitignore 排除、裡面沒有被追蹤的檔案時才算 | B | `clean-project-artifacts.ps1`；之後用專案的安裝或建置指令重新產生 |

已知程式與官方做法（列在 `Hint`）：

| 程式 | 位置 | 官方做法 |
|---|---|---|
| Playwright 瀏覽器 | `%LOCALAPPDATA%\ms-playwright` | `npx playwright uninstall` 移除目前安裝用的瀏覽器，加 `--all` 移除所有安裝的瀏覽器；某個瀏覽器版本不再被任何安裝需要時，Playwright 也會自動刪除 |
| JetBrains IDE | `%APPDATA%\JetBrains\<產品><版本>`（設定）、`%LOCALAPPDATA%\JetBrains\<產品><版本>`（快取） | 說明 > Delete Leftover IDE Directories。安裝新的主要版本時，超過 180 天沒更新的舊版快取與紀錄檔會自動刪除；設定與外掛資料夾要手動刪才會消失 |
| Ollama 模型 | `~\.ollama\models` | `ollama ls` 再 `ollama rm <模型>`。不要手動刪 blob 檔案，模型之間會共用 |
| DirectX／顯示卡著色器快取 | `%LOCALAPPDATA%\D3DSCache`、`NVIDIA\DXCache`、`AMD\DxCache` | 用磁碟清理勾選「DirectX 著色器快取」最安全；之後遊戲會重新編譯著色器，前幾次可能卡頓 |
| 編輯器擴充功能 | `~\.vscode\extensions`、`~\.cursor\extensions` | 在編輯器的擴充功能頁面解除安裝 |
| Android SDK 與模擬器 | `~\.android`、`%LOCALAPPDATA%\Android\Sdk` | Android Studio 的 Device Manager 與 SDK Manager |
| Docker | `%LOCALAPPDATA%\Docker` | 先 `docker system df`，再 `docker system prune` 或 Docker Desktop 的清理功能 |
| LM Studio、Hugging Face | `~\.lmstudio`、`~\.cache\huggingface` | LM Studio 的 My Models 頁面；`huggingface-cli delete-cache` |

## Compact OS（`scan-system-items.ps1` 的 `compact-os` 項目）

這是設定，不是要刪除的檔案：讓 Windows 把系統檔以壓縮方式存放。Microsoft 對 Windows 10 1607 的資料顯示可省下約 2.75～4.75 GB。由系統管理員用 `compact.exe /CompactOS:query` 查詢、`compact.exe /CompactOS:always` 開啟、`compact.exe /CompactOS:never` 關閉。只在系統磁碟很小或快滿時建議；讀取系統檔時要解壓縮，舊電腦可能稍慢。本 skill 只回報狀態；查詢指令只有英文輸出能直接判斷，其他語言時改看幾個常見系統檔有沒有被 WOF 壓縮（`likely-compact`／`likely-not-compact`）。

## Git 專案與 worktree（`scan-git-projects.ps1`）

| 判斷 | 意思 | 怎麼做 |
|---|---|---|
| `keep` | `Reasons` 裡至少有一個原因（未提交、未追蹤、stash、未推送的提交、沒有遠端、只存在本機的被忽略檔案如 `.env`、有其他 worktree 依附、裡面有其他專案（包含藏在 `node_modules` 等被忽略資料夾裡的）、裡面有 junction／符號連結、有分支沒有 upstream、upstream 的 ref 已不存在、遠端追蹤紀錄超過 30 天或時間不明、有提交只在本機的 tag 或其他非分支 ref 上（`local-refs`）、有本機分支沒合併進預設分支（`unmerged-branch`）、分支追蹤的是指回自己的遠端（`self-remote`）、設定裡有網路路徑（`network-path`）、有無法確認安全的 git 設定或指標檔（`unverified-paths`）、索引裡有子模組或巢狀 repo 的指標（gitlink，`nested-repos`）、最近還有在動…） | 不動，告訴使用者原因 |
| `keep-artifacts-ok` | 資料夾要保留，但裡面被 gitignore 排除的專案產物可以清 | `clean-project-artifacts.ps1` |
| `removable` | 全部已提交；每個本機分支都在它的 upstream 上（依上次 fetch 的紀錄）且已合併進預設分支；沒有只在本機 tag、notes 或其他非分支 ref 上的提交（`git rev-list --all --not --branches --remotes`，stash 另外算）；沒有只在本機的東西；最近也沒有動 | 另外建立的 worktree：`remove-worktree.ps1`（分支保留）。主資料夾：使用者看過原因後自己刪；沒有腳本會刪除整個專案 |
| `prune` | 資料夾已經不在的 worktree，只剩 git 的紀錄 | `remove-worktree.ps1 -Repo <專案> -Prune` |

「已推送」指分支的提交都在它 upstream 在本機的遠端追蹤分支上（例如 `refs/remotes/origin/main`），而且目前簽出分支的提交都在某個遠端追蹤分支上。**掃描不 fetch、不使用任何網路協定**：不執行 `fetch`、`ls-remote` 或其他遠端指令，所以結果只和上次 fetch 或 push 一樣新。每個分支的 `UpstreamUpdated` 取該遠端上次 fetch 的時間與該 ref 的 reflog（`.git/logs/refs/remotes/...`）修改時間中較新的一個，不知道時是空的；遠端上次 fetch 的時間來自每一份 `FETCH_HEAD`（主資料夾在 `.git`，其他 worktree 在 `.git/worktrees/<名稱>`），只算給檔案裡記錄的網址所對應的遠端。`LastFetch` 是其中最新的；JSON 的 `remoteData.note` 與文字輸出都會註明「依上次 fetch 的紀錄，可能不是最新」。有分支沒有 upstream（`no-upstream`）、upstream 的 ref 已不存在（`upstream-gone`），或紀錄超過 `-MaxRemoteAgeDays`（預設 30 天）或時間不明（`remote-stale`）時，主資料夾一律 `keep`；使用者可以自己在那個專案執行 `git fetch` 後重新掃描。網址解析後指回專案自己的遠端（例如 `git remote add self .`）不採用：它的遠端追蹤分支不算已推送。遠端已刪除的分支（例如 squash merge 之後），在加 `--prune` 的 fetch 移除它的遠端追蹤分支之前看起來仍像已推送，所以只要有本機分支沒合併進預設分支，主資料夾就保留（`unmerged-branch`）。遠端也有、但指向不在任何遠端分支上的提交的 tag 也會算成 `local-refs`，因為 tag 不是遠端追蹤分支。

**掃描的範圍。** 預設只找常見的開發資料夾：使用者資料夾底下的 `source`、`repos`、`Code`、`Projects`、`dev`、`GitHub`，`文件\GitHub`，以及每顆本機固定磁碟根目錄的 `Code`、`src`、`repos`、`Projects`、`dev`、`GitHub`（往下最多 `-MaxDepth` 層）。不論在哪一層，都不進入 `Downloads`（下載）、`Desktop`（桌面）、OneDrive（含商用帳號的「OneDrive - 公司名」資料夾）、暫存資料夾與 `AppData`：這些地方的檔案常常來自別人，下載來的專案設定可能讓 git 連到其他電腦。預設資料夾本身位在這些位置裡（例如「文件」被重新導向到 OneDrive）時會略過並列出。`-Roots` 可改掃其他位置（底下同名的資料夾仍然略過）；不要指到下載資料夾等放來路不明檔案的地方。JSON（`scope`）與文字輸出都會列出實際掃描與略過的資料夾。

**只有證明 repo 裡寫的每個路徑都在本機，才執行 git（白名單）。** git 會照 repo 檔案裡寫的路徑開檔，所以 UNC 路徑（`\\主機\分享`、`//主機/分享`、`\??\UNC\主機\分享`、`/??/UNC/...`）、帶主機名稱的 `file://` 網址或網路磁碟機上的路徑，會讓 git 經 SMB 連到其他電腦（可能送出 NTLM 認證）。對一個專案執行任何 git 指令之前（掃描、`remove-worktree.ps1`、`-Prune`、`clean-project-artifacts.ps1`；`Invoke-PccGit` 對每個收到的資料夾也會檢查），本工具會自己讀 git 可能讀的每個設定與指標檔，不經過 git，也不跟進連結：`.git` 檔、`commondir`、`config` 與 `config.worktree` 以及透過 `include.path`／`includeIf.*.path` 找得到的每個檔案（條件一律當成成立，最多 10 層）、`objects/info/alternates`（遞迴）、`objects/info/http-alternates`（存在就擋）、`worktrees/*/gitdir` 與 `worktrees/*/commondir`、`.gitmodules` 與它列出的子模組的 `.git` 檔。掃描與 `remove-worktree.ps1` 也會先走訪 worktree（不跟進連結），檢查每個連結指向哪裡、裡面找到的每個 `.git` 檔（含沒列在 `.gitmodules` 的 gitlink、`node_modules` 裡的專案）。

- **讀原始位元組。** 只讀沒有 BOM 或 UTF-8 BOM、沒有 NUL、是有效 UTF-8、1 MB 以內的檔案；其他（例如 UTF-16）一律 `unverified-paths`。和 git 一樣只用 `\n` 分行，`\r` 算在內容裡。
- **路徑值必須在白名單內。** 每個路徑值（`.git` 檔的 `gitdir:`、`commondir`、alternates 的每一行、`worktrees/*/gitdir`、`worktrees/*/commondir`、子模組的 `.git` 檔、`include.path`、`includeIf.*.path`、`core.worktree`、`core.excludesFile`、`core.attributesFile`、`core.hooksPath`、`mailmap.file`、`diff.orderFile`、`blame.ignoreRevsFile`、`commit.template`、`init.templateDir`、`gpg.ssh.allowedSignersFile`）只接受：`X:\...`／`X:/...`，或不以分隔字元、`%`、`~` 開頭的相對路徑（設定檔裡的 `~/` 展開後通過也可以）；不含 `? * " < > |`、NUL 或控制字元，不含 `GLOBALROOT` 或 `::`，冒號只能是第二個字元（所以 `Z:x` 不接受），前後沒有空白；`GetFullPath` 成功；磁碟是本機固定磁碟（`DriveType` 為 Fixed，網路、抽取式、光碟都不接受），且 `QueryDosDevice` 的目標是本機磁碟區（`\Device\HarddiskVolumeN`）或 `subst` 到本機資料夾（`subst` 到 `\??\UNC\` 或 `\Device\Mup` 不接受）；路徑上每個存在的部分都是一般資料夾，或目標同樣通過這些檢查的 junction／符號連結。路徑後段不存在可以接受，因為 git 只會在本機找不到（例如資料夾已刪掉的 worktree）。其他值一律讓專案 `unverified-paths`（是 UNC 路徑時為 `network-path`），並列出檔案、行號與設定鍵。
- **其他設定行**（不是路徑的值，例如 `url`、`user.name`）仍用黑名單：依 git 規則處理跳脫字元後，含兩個連續的分隔字元（`\\`、`//`、`\/`、`/\`；緊接在 `https://`、`ssh://` 這類網址協定後的除外，`file:` 一律擋下）、裝置路徑寫法（`\??\`、`\\.\`、`\\?\`，斜線寫法也算）、`GLOBALROOT`、`%(prefix)`（去掉引號後也檢查）、控制字元或 NUL（處理跳脫字元後）、網路磁碟機的磁碟代號，或以反斜線結尾（接續行，註解行也算），就擋下。
- 也會擋下：檔案讀不到或是 junction／符號連結、區段標頭看不懂、include 超過 10 層、git 資料夾裡有 junction／符號連結或讀不到的資料夾、加了引號的 alternates 行、要檢查的連結或 `.git` 檔超過 2000 個。

PowerShell 自己要開啟 git 輸出的路徑（`rev-parse`、`worktree list`）前，以及掃描的起點，也用同一套白名單。這些規則可能讓無害的專案也被保留（例如放在隨身碟上的 worktree、設定值本來就含 `//`），這是刻意的。每次呼叫 git 也都會加上 `log.mailmap=false`、`mailmap.file=`、`mailmap.blob=`。限制：檢查結果在同一次執行內會快取（檢查之後、執行 git 之前才被改掉的檔案看不到；這個檢查與使用之間的時間差是可接受的，因為要專案的擁有者在掃描當下去改才會發生），也不檢查使用者自己的全域／系統 git 設定。

**不執行專案自己設定裡的指令。** 專案資料夾可能來自別人（例如下載解壓縮、連同 `.git` 的壓縮檔），而 git 會執行設定檔裡指定的指令。每次呼叫 git 都會關閉 `core.fsmonitor`、hook（`core.hooksPath` 指到不存在的資料夾）、`log.showSignature` 與 `core.askPass`，不允許任何傳輸協定（`protocol.allow=never`，另外把 `file`、`git`、`ssh`、`http`、`https`、`ext` 都設成 `never`；remote helper 也會被擋下），設定 `GIT_OPTIONAL_LOCKS=0` 與 `GIT_NO_LAZY_FETCH=1`（partial clone 缺物件時不會自動下載，git 2.44 起），並關閉自動 gc／maintenance。執行 `git status` 與 `git worktree remove` 前，專案自己設定（`local`／`worktree` 範圍，含它 include 的檔案）裡的 `filter.<名稱>.clean`／`smudge`／`process` 會改用系統／全域設定的值（例如 Git LFS），沒有就改成不執行任何東西的空值。`git status` 完全不看子模組（`--ignore-submodules=all`，git 不會去讀子模組的 `.git` 檔與設定）；改用 `git ls-files -s` 數出索引裡子模組與巢狀 repo 的指標（gitlink，模式 `160000`，含沒列在 `.gitmodules` 的），有任何 gitlink 就判為 `keep`（`nested-repos`），`remove-worktree.ps1` 也會拒絕。已簽出的子模組會被當成獨立的專案檢查。

沒有覆寫、因為本工具執行的指令不會用到的鍵：`credential.helper`、`core.sshCommand`、`core.gitProxy`、`remote.<名稱>.uploadpack`／`receivepack` 與 `remote.<名稱>.vcs`（只有 fetch、ls-remote、push 等連網指令會用到，本工具都不執行；注意 `remote.<名稱>.vcs` 可以用相對路徑指定程式，會執行專案裡的檔案，所以也不要在不信任的專案裡自己執行連網指令）、`diff.external`、`diff.<驅動程式>.textconv`、`core.pager`（輸出不是終端機）、`core.editor`、`gpg.program`（簽章驗證已關閉）、merge 驅動程式。需要 git 2.26 以上（`git config --show-scope`）；較舊的 git 讀取狀態會失敗而判為 `keep`。這只防止設定檔裡指定的指令被執行，無法防範 git 本身的漏洞。

`remove-worktree.ps1` 也會拒絕裡面有 junction／符號連結（Git for Windows 刪除 worktree 時會跟進 junction）、其他 git 專案（任何深度的 `.git`，包含被忽略的資料夾裡），或只在雲端的檔案的 worktree。預覽會列出所有會跟著 worktree 一起刪掉的被忽略項目與大小，包含視為可重新產生的資料夾（`logs`、`out`、`tmp`、`dist`、`.idea`、`.vs`…）。

## 已安裝程式（`scan-installed-apps.ps1`）

- 大小：`FolderBytes` 是安裝資料夾的實測大小（不含 AppData 裡的資料）；`EstimatedBytes` 是安裝程式自己登記的估計值，常常不準。`SharesFolderWith` 或 `InsideFolderOf` 有值時（Office 各元件、Steam 資料夾裡的遊戲），大小不能相加。
- 最後使用：UserAssist（不需管理員）只記錄目前使用者從開始功能表、桌面或檔案總管啟動的程式；Prefetch（需要管理員）記錄所有執行方式但只保留最近的紀錄；`FolderLastWrite` 只是程式或更新程式最後寫入的時間。「無紀錄」不等於「沒用過」。
- 要不要移除一律由使用者決定，用「設定 > 應用程式 > 已安裝的應用程式」或官方解除安裝程式處理。Microsoft Store 應用程式不在這份清單裡。

## 已知陷阱

- **Junction／符號連結**：使用者常把大資料夾搬到 D 槽，在 C 槽留下 junction。從 C 槽路徑量到的大小其實在 D 槽，清掉釋放的也是 D 槽。`scan-cleanup-targets.ps1` 會標出實際位置，`Get-PccDirStats` 不會跟隨子層 junction。
- **最後存取時間不可靠**：掃描本身會更新資料夾的存取時間，不能用來判斷「最近有沒有在用」。改看檔案的最後修改時間、程式設定檔或使用紀錄。
- **同時寫入抵銷**：清理期間其他程式（AI 工具、下載、編譯）持續寫入時，磁碟可用空間的差值會小於實際清掉的量。報告時要說明。
