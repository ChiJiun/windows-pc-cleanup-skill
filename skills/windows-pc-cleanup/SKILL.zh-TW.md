---
name: windows-pc-cleanup
description: 在 Windows 電腦上做完整掃描、分級清理、檔案整理與軟硬體健康檢查，最後產生可溯源的 HTML 總整報告。每一個會改動電腦的步驟都要先取得使用者確認，並留下可還原的紀錄。當使用者說「清理電腦」「釋放磁碟空間」「電腦變慢」「記憶體不夠」「整理下載資料夾／桌面」「檢查電腦健康」「看工作管理員有沒有異常」，或要求 Windows 版的 disk cleanup / PC cleaner 時使用。不適用於 macOS、Linux 或伺服器。
---

[English](SKILL.md) | 繁體中文

> 這是 `SKILL.md`（英文版）的繁體中文對照版，兩者內容一一對應。Claude Code 實際載入的是 `SKILL.md`。

# Windows 電腦清理與健康檢查

目標：讓電腦回到乾淨、順暢的狀態，同時**不弄壞任何東西、不刪掉使用者還要的資料**，而且事後能說清楚做了什麼、怎麼還原。

## 最高原則（每一步都適用）

1. **先看、後問、再動。** 掃描一律唯讀。git 掃描不 fetch、不使用任何網路協定，預設只找常見的開發資料夾（不找下載、桌面、OneDrive、暫存、AppData）；只有 git 設定與指標檔裡寫的路徑都證明在本機固定磁碟上（白名單）才執行 git，其他專案一律跳過（保留）。任何刪除、搬移、解除安裝、結束程序、改設定之前，都要先把「要做什麼、影響多大、能不能還原」講清楚，等使用者明確同意。前一輪的同意不能延伸到下一批。
2. **預設試跑。** `clean-old-files.ps1`、`clear-folder.ps1`、`organize-apply.ps1`、`organize-undo.ps1` 不加 `-Apply` 只會列出結果。先跑一次試跑，把數字給使用者看，同意後才加 `-Apply`。
3. **能進資源回收筒就不要永久刪除。** 永久刪除使用者資料（清空資源回收筒、刪虛擬機、`unregistervm --delete`、不經資源回收筒刪除使用者檔案）要另外單獨確認，並明講「無法復原」。
   - **唯一的例外是 A 類的暫存與快取**（Temp 舊檔、應用程式快取、套件管理器快取）：它們會自動重建、沒有還原價值，送資源回收筒只會拖慢速度又占空間，所以 `clean-old-files.ps1`（未加 `-Recycle`）和 `clear-folder.ps1` 會直接刪除。詢問 A 類時必須明講「這些會直接刪除、不進資源回收筒」，使用者同意 A 類即視為同意這一點；沒講就不算同意。
   - 送資源回收筒的腳本會先檢查放不放得下（網路或卸除式磁碟、資源回收筒被停用、項目大於上限時，Windows 會不經詢問直接永久刪除）。放不下的項目會保留原檔並記為失敗，這時要回報使用者，改用隔離資料夾或另外詢問。
4. **每個動作都要記錄。** 用本 skill 腳本做的動作會自動寫進 `actions.jsonl`；用其他指令做的（`conda clean`、`docker builder prune`、官方解除安裝程式、手動刪虛擬機），要立刻用 `log-action.ps1` 補記，釋放量用前後 `measure-free.ps1` 的實測差值。使用者決定「不做」或「之後再說」的項目，也用 `-Result skipped` / `pending` 記下來。
5. **數字要誠實。** 估計值和實測值分開說。實測比預期少時要找原因並更正之前的說法（常見原因：硬連結重複計算、junction 讓空間其實在別的磁碟、同時有其他程式在寫入）。
6. **不碰不屬於這次任務的東西。** 其他 AI session、開發伺服器、使用者正在用的程式，就算看起來是殘留，也只回報、不結束，除非使用者明確指示。
7. **敏感檔只看檔名。** 密碼、復原碼、證件、存摺這類檔案不要打開，不要把內容或檔名送到外部服務；只提醒使用者改存到密碼管理器或安全位置。`organize-plan.ps1` 只會印出敏感檔的數量和去處，不印檔名；需要確認時請使用者自己打開計畫 CSV 查看。

詳細規則見 [references/zh-TW/safety-rules.md](references/zh-TW/safety-rules.md)。

## 執行環境

- 腳本在本檔所在資料夾底下的 `scripts/`，相容 Windows PowerShell 5.1 與 PowerShell 7。用 `powershell -ExecutionPolicy Bypass -File <腳本> ...` 執行。下面範例中的 `scripts/...` 都是相對於本 skill 資料夾；目前目錄不同時請改用完整路徑（例如 `%USERPROFILE%\.claude\skills\windows-pc-cleanup\scripts\...` 或 plugin 安裝的位置）。
- 腳本檔是 **UTF-8 with BOM**（5.1 沒有 BOM 會把中文讀成亂碼）。修改後要保留 BOM。
- 大多數掃描不需要系統管理員權限。需要權限的項目（Windows Update 快取、系統 Temp、`Optimize-VHD`、WinSxS 分析、系統還原點用量、Minidump、Prefetch）就列為「請使用者自己做」，並附上步驟。腳本不會嘗試提權，沒有權限也不會失敗，而是把這些值標成 `needs-admin`。
- 常見的 PowerShell 陷阱見 [references/zh-TW/powershell-pitfalls.md](references/zh-TW/powershell-pitfalls.md)。

### 語言

- **用使用者的語言回答。** 建立工作階段時，對 `new-session.ps1` 傳入對應的 `-Lang`（使用者用中文就傳 `zh-TW`，其他語言傳 `en`）。語言會記錄在 `baseline.json`，之後同一個工作階段的腳本會自動沿用。
- 所有腳本都接受 `-Lang zh-TW` 或 `-Lang en`，控制腳本輸出訊息與 HTML 報告的語言。沒有指定 `-Lang` 時，依序採用：
  1. 環境變數 `PCC_LANG`
  2. 工作階段 `baseline.json` 裡記錄的語言（由 `new-session.ps1 -Lang` 寫入）
  3. 系統介面語言（`zh*` 用 `zh-TW`，其他用 `en`）
- 注意 `PCC_LANG` 的優先順序高於工作階段記錄的語言；若環境中設了 `PCC_LANG` 而它和使用者的語言不同，就在每個腳本明確加上 `-Lang`。
- 檔案整理規則也依語言自動選擇（沒有指定 `-RulesFile` 時）：`assets/organize-rules.default.json` 用中文資料夾名稱（例如「文件」「圖片」），`assets/organize-rules.en.json` 用英文資料夾名稱（例如 Documents、Images）。

## 流程

### 0. 建立工作階段

```powershell
$S = powershell -ExecutionPolicy Bypass -File scripts/new-session.ps1 -Lang zh-TW   # 印出工作階段資料夾路徑；英文使用者改用 -Lang en
```

之後所有腳本都要帶 `-SessionDir $S`。`baseline.json` 會記下開始時的磁碟空間和這次使用的語言，報告用它比較前後差異。

### 1. 唯讀掃描

依序（可平行）執行：

| 腳本 | 內容 | 備註 |
|---|---|---|
| `scan-overview.ps1` | 硬體、磁碟、記憶體、記憶體占用前幾名 | 數秒 |
| `scan-cleanup-targets.ps1` | 暫存、快取（Chrome／Edge／Brave 的每個設定檔、Firefox、Teams、VS Code、Slack、Spotify、Zoom、Steam 著色器快取、套件管理器含 Cargo、Go、Maven、pnpm）、資源回收筒、Docker、使用者資料夾的 junction | 會標出實際所在磁碟與「程式使用中」。npm／pip／uv／pnpm／yarn／Go 有安裝時用它們自己的指令（例如 `npm config get cache`）查實際位置；加 `-SkipToolQueries` 可略過這些指令 |
| `scan-startup.ps1` | 開機啟動項目（含是否已停用）、登入時執行的排程工作 | |
| `scan-large-items.ps1` | 大型檔案；各磁碟根目錄（**含系統磁碟**）、使用者資料夾、`AppData\Local`、Windows 資料夾底下的資料夾大小 | 每顆磁碟只用快速走訪器走一次，整顆磁碟通常數分鐘。**放背景執行。** 一般權限讀不到的資料夾記在 `rootTotals.UnreadableDirs`（大小是下限） |
| `scan-system-items.ps1` | 系統層項目：`Windows.old`、`$WINDOWS.~BT`／`~WS`、`hiberfil.sys`、`pagefile.sys`／`swapfile.sys`、系統還原點與陰影複製、WinSxS、傳遞最佳化快取、Windows 錯誤報告、Minidump／`MEMORY.DMP`、縮圖快取 | 全部是 C 類。需要管理員才能取得的值（WinSxS 分析、陰影複製用量、Minidump）標成 `needs-admin`，`AdminSteps` 附使用者自己查看的步驟；不要嘗試提權 |
| `scan-installed-apps.ps1` | 已安裝程式（Uninstall 登錄機碼：HKLM 64／32 位元與 HKCU）：發行者、版本、安裝日期、估計與實測大小、位置、有沒有 `UninstallString`、最後使用的線索 | 只列出，不解除安裝。約 2～4 分鐘（主要花在量測安裝資料夾大小；加 `-SkipFolderSize` 不到 1 分鐘） |
| `scan-app-data.ps1` | 用**通則**找空間，不需要逐一記住每個程式：依名稱找快取資料夾（`AppData` 裡任何位置的 `Code Cache`、`GPUCache`、`ShaderCache`、`DXCache`、`Cache`…，以及 `~\.cache` 底下每個工具的資料夾）；同一層有較新版本、而且 90 天沒有任何檔案變動的舊版本（例如 `IntelliJIdea2026.3` 旁的 `IntelliJIdea2024.1`、`chromium-1140` 旁的 `chromium-1091`）；大型資料夾（`~\.ollama`、`~\.android`、`AppData` 裡的大資料夾）與其中多少比例很久沒動 | 在 `scan-cleanup-targets.ps1` 之後執行，已列過的位置不會重複列。已知程式在 `Hint` 附上官方清理方式（Playwright、JetBrains、Ollama、DirectX 著色器快取、編輯器擴充功能、Android、Docker、LM Studio、Hugging Face）。項目是 A 類（瀏覽器核心與顯示卡快取）或 B 類 |
| `scan-git-projects.ps1` | 常見開發資料夾（使用者資料夾底下的 `source`、`repos`、`Code`、`Projects`、`dev`、`GitHub`，`文件\GitHub`，以及各磁碟根目錄的 `Code`、`src`、`repos`、`Projects`、`dev`、`GitHub`；不找 `Downloads`、`Desktop`、OneDrive、暫存、`AppData`）底下的 git 專案與 worktree：每個資料夾的內容有沒有推送（**不 fetch、不使用網路協定**：每個分支和它 upstream 在本機的遠端追蹤分支比較，也就是上次 fetch 或 push 的紀錄，並列出紀錄的日期）、有沒有合併進預設分支、有沒有未提交／未追蹤／stash／只存在本機的被忽略檔案，並給出判斷：`keep`、`keep-artifacts-ok`、`removable` 或 `prune` 與原因。也列出被 gitignore 排除、且和專案檔相符的專案產物（`node_modules`、`target`、`.venv`、`bin`／`obj`…） | 結果可能不是最新。有分支沒有 upstream、upstream 的 ref 已不存在，或紀錄超過 `-MaxRemoteAgeDays`（30）天、時間不明時，主資料夾一律 `keep`；請使用者自己在那個專案執行 `git fetch` 後重新掃描。專案自己設定裡會執行的指令（`core.fsmonitor`、filter、hook）不會執行。資料夾裡有 junction／符號連結，或被忽略的資料夾裡藏有其他 git 專案時，一律不判為 `removable`。git 檔案裡寫了網路路徑，或有極保守預檢無法確認的內容（`https://` 這類網址以外的連續兩個分隔字元、`%(prefix)`、行尾反斜線、連結、讀不到的檔案）的專案，判為保留（`network-path`／`unverified-paths`），不對它執行 git。`-Roots` 可改掃其他位置；不要指到下載資料夾等放來路不明檔案的地方。輸出會列出實際掃描的資料夾 |
| `health-check.ps1` | CPU 拆解、記憶體、磁碟健康與剩餘空間（系統磁碟門檻較嚴）、電池、裝置、Defender、事件紀錄、Windows Update 錯誤、重複／殘留程序、效能設定（電源計畫／電源模式、儲存空間感知、非微軟自動啟動服務、SSD TRIM、磁碟最佳化排程、背景應用程式） | 見第 5 步。設定只讀取、不修改 |
| `scan-memory.ps1` | 記憶體元兇：已認可（commit）／上限、分頁檔、Standby／Modified、壓縮記憶體、核心集區；依應用程式彙總（子程序歸到根應用）、父程序已結束的殘留程序與可能來源、取樣期間持續成長的程序、WSL 用量與 `.wslconfig` | 預設取樣 30 秒（`-SampleSeconds 0` 不取樣）。使用者說「記憶體不夠」「電腦很卡」時優先跑。只讀取，結果寫進 `memory.json` |

`scan-system-items.ps1` 另外回報 Compact OS 是否開啟（`compact-os`，附系統磁碟剩餘空間）；這是可以建議的設定，不是要刪除的東西。

掃描期間不要對使用者說「可以清 X GB」，等全部結果出來、去掉重複計算後再說。

### 2. 分級報告，請使用者決定

把結果分成三級，用表格呈現（項目、大小、實際位置、怎麼清、能不能還原）：

- **A 類（低風險）**：快取與暫存，刪了會自動重建。例如超過 7 天的 Temp 檔、瀏覽器／Teams／VS Code 快取（程式要先關）、套件管理器快取（用官方指令）、當機傾印、`scan-app-data.ps1` 找到的瀏覽器核心與顯示卡快取、資料夾已不存在的 worktree 紀錄（`prune`）。
- **B 類（要使用者判斷）**：`scan-app-data.ps1` 找到的一般 `Cache` 資料夾、程式舊版本與大型資料夾、判斷為 `removable` 的 git 資料夾、被 gitignore 排除的專案產物、舊的 conda 環境、虛擬機、模擬器、遊戲、Downloads 裡的安裝檔與重複檔、AI 工具的舊 session 暫存。對每一項提供判斷依據（最後使用時間、用途推測、設定檔內容），不要只丟一個大小。
- **C 類（只能使用者自己做或需要權限）**：系統 Temp、Windows Update 快取、`scan-system-items.ps1` 列出的所有項目（Windows.old、升級暫存、休眠檔、系統還原點、WinSxS、傳遞最佳化、錯誤報告、記憶體傾印、縮圖快取）、虛擬硬碟壓縮、開啟 Compact OS、換電池、更新驅動。給出官方做法（例如「設定 > 系統 > 儲存空間 > 暫存檔案」、磁碟清理、`powercfg /h off` 與它的副作用），讓使用者自己做。分頁檔與交換檔只列出供參考，絕對不要建議刪除。

用 `AskUserQuestion`（可多選）讓使用者勾選。使用者問「這是什麼」時，先唯讀調查再回答，不要猜。

各位置的清理方式與注意事項見 [references/zh-TW/cleanup-catalog.md](references/zh-TW/cleanup-catalog.md)。

### 3. 執行使用者同意的項目

- 每個項目執行前，再確認一次相關程式沒有在執行；執行中就跳過並記錄 `skipped`。
- Temp：`clean-old-files.ps1 -Path $env:TEMP -OlderThanDays 7 -ExcludeTopLevel claude -Apply`（先不加 `-Apply` 試跑）。會直接刪除、不進資源回收筒（見最高原則第 3 條的例外）。
- 快取資料夾：`clear-folder.ps1 -Path <路徑> -ProcessNames <程式> -Apply`。同樣直接刪除。資料夾裡的 junction 與符號連結只會刪除連結本身，不會碰到它指向的資料。
- 這兩支腳本會拒絕系統與程式資料夾、磁碟根目錄、使用者資料夾本身、整個 `AppData`／`Local`／`Roaming`／`LocalLow`、`PCCleanup` 工作階段資料夾，以及（沒加 `-Recycle` 時）文件、桌面、下載、圖片、OneDrive 等個人資料夾。判斷用的是最終實際位置。被拒絕時不要想辦法繞過，告訴使用者，改用資源回收筒或請使用者手動處理。
- 套件管理器：`conda clean --all -y`、`npm cache clean --force`、`pip cache purge`、`uv cache clean`、`pnpm store prune`、`docker builder prune -f`。執行前後各跑一次 `measure-free.ps1`，再用 `log-action.ps1` 記錄實測差值。
- 找可以移除的軟體：`scan-installed-apps.ps1` 依大小列出程式、安裝日期與最後使用的線索。要說明線索的可靠程度：UserAssist 只記錄從開始功能表、桌面或檔案總管啟動的程式；Prefetch 需要系統管理員；資料夾修改時間只能參考。「無紀錄」不等於「沒用過」。和其他程式共用或位在其他程式資料夾裡的（Office 各元件、Steam 資料夾裡的遊戲）會標出來，避免大小重複相加。
- 軟體：一律用官方解除安裝程式（登錄檔的 `UninstallString`），不要直接刪程式資料夾。GUI 解除安裝程式要請使用者自己點完；完成後再檢查殘留（程式資料夾、`AppData`、開始功能表捷徑、開機啟動項），殘留的清除也要記錄。
- 專案產物：`clean-project-artifacts.ps1 -Path <資料夾>` 先預覽，使用者同意後加 `-Apply`。只有在資料夾名稱與同層的專案檔相符（例如 `package.json` 旁的 `node_modules`）、位在 git 專案裡、被 gitignore 排除、裡面沒有被追蹤的檔案、裡面沒有其他 git 專案（任何深度的 `.git`）、不是連結時才會刪。刪除是永久的（產物通常太大，資源回收筒放不下）；紀錄會寫明怎麼重新產生（`npm install`、`cargo build`…）。
- git worktree：`remove-worktree.ps1 -Path <worktree>` 先預覽，`-Apply` 才執行 `git worktree remove`（不加 `--force`）。專案的主資料夾、被鎖定的 worktree、有未提交／未追蹤／只存在本機的被忽略檔案，HEAD 不在分支上且有其他地方沒有的提交、裡面有 junction／符號連結（`git worktree remove` 會跟進連結刪掉它指向的資料）、裡面有其他 git 專案，或有只在雲端的檔案，都會拒絕。預覽會列出會一起刪掉的被忽略項目（專案產物，以及 `logs`、`out`、`tmp`、`.idea`、`.vs`…）與大小，要給使用者看。分支會保留。資料夾已經不在的 worktree 用 `remove-worktree.ps1 -Repo <專案> -Prune`（再加 `-Apply`）。
- 整個專案絕對不用腳本刪除。就算 `scan-git-projects.ps1` 判斷為 `removable`（全部已推送、沒有只在本機的東西、最近沒有動），也要把原因給使用者看，由使用者自己一個一個刪（送資源回收筒）。有未推送、未提交、stash、只存在本機的被忽略檔案、含連結或其他專案，或無法從本機的遠端追蹤紀錄確認（沒有 upstream、upstream 已不存在、紀錄太舊、有分支沒合併進預設分支、有提交只在本機的 tag 或其他 ref 上），或 git 設定裡有網路路徑的，一律是 `keep`。
- `scan-app-data.ps1` 找到的舊版本與一般快取：優先用 `Hint` 裡程式自己的方法（例如 `npx playwright uninstall`、`ollama rm <模型>`、JetBrains 的「說明 > Delete Leftover IDE Directories」、用磁碟清理清 DirectX 著色器快取）。沒有的話先關閉程式（看 `RunningApps`）再用 `clear-folder.ps1`。模型庫等大型資料夾不要手動刪。
- 虛擬機：先用 `VBoxManage showvminfo` 確認是關機狀態，再 `VBoxManage unregistervm <名稱> --delete`。這是永久刪除。
- 資源回收筒：只有使用者明確同意「永久刪除」才清空。

### 4. 檔案整理（例如 Downloads）

1. `organize-plan.ps1 -Root <資料夾>` 產生計畫 CSV（不搬任何東西）。沒有指定 `-RulesFile` 時依語言自動選擇規則檔：`zh-TW` 用 `assets/organize-rules.default.json`（中文資料夾名稱），`en` 用 `assets/organize-rules.en.json`（英文資料夾名稱）。可複製一份修改後用 `-RulesFile` 指定。
   - 還在下載的檔案（`.crdownload`、`.part`、`.partial`、`.opdownload`、`.download`、`.tmp`、`.!ut`、`.bc!`、`.aria2`）和 10 分鐘內修改過的檔案、資料夾不會列入計畫（會印出數量）。時間用 `-MinAgeMinutes` 調整，副檔名用規則檔的 `inProgress.extensions` 調整。
   - 腳本會拒絕整理磁碟根目錄、使用者資料夾本身或上層、系統與程式資料夾、預設使用者設定檔、`.ssh`／`.gnupg`、`AppData`（只允許 Temp 底下的子資料夾），因為子資料夾會被整批搬走。判斷用的是最終實際位置（經過 junction、symlink、短檔名、本機系統管理共用之後），解析不出實際位置也會拒絕。只有使用者明確要求、而且了解風險時才加 `-AllowUnsafeRoot`。
2. 先跟使用者確認整理方式（依類型、類型＋主題、類型＋年份），以及安裝檔、重複檔、已解壓縮的壓縮檔、子資料夾各要怎麼處理。
3. 把預覽給使用者看：各資料夾數量、每個主題分到哪些檔案、要移除哪些檔案和原因。分錯的就調整規則重產計畫。**敏感檔要特別點出來。**
4. 使用者同意後才執行 `organize-apply.ps1 -Plan <計畫> -Apply`。紀錄和 `organize-undo.ps1` 會複製到整理目標底下的紀錄資料夾（規則檔的 `logFolder`，中文規則為 `_整理紀錄`，英文規則為 `_organize-logs`），就算工作階段資料夾被刪也能還原。
   - 移除項目預設送資源回收筒；放不進資源回收筒的會保留原檔並記為 `FAILED`。想要每一項都能用 `organize-undo.ps1` 還原，加 `-QuarantineDir <隔離資料夾>`。
   - 送進資源回收筒的項目，在整理紀錄 CSV 的 `Final` 欄標記為語言無關的 `(RecycleBin)`。`organize-undo.ps1` 仍可讀取舊版紀錄中的 `(資源回收筒)` 標記。
   - 重複檔在移除前會重新確認保留的那份還在、內容仍相同，否則略過。
5. 驗證：最上層沒有散落的檔案、各資料夾數量和計畫相符、資源回收筒的數量相符。紀錄中有 `FAILED` 或 `SKIPPED` 的項目要逐一回報。
6. 還原：`organize-undo.ps1 -Log <紀錄> -Apply`。有任何項目沒有回到原位（失敗、找不到、原位置已有同名項目）時結束代碼為 1，要把這些項目告訴使用者。

### 5. 軟硬體健康檢查

1. 執行 `health-check.ps1`，它會產生 findings（嚴重／注意／資訊），每一項都附建議。
2. 使用者要求「看工作管理員」時，可以用 computer use 打開工作管理員並截圖。**注意：** 系統管理員帳號下的工作管理員是以提高的權限執行，Windows 的 UIPI 會擋掉 computer use 的點擊與按鍵，所以只能看到預設畫面。這時改用效能計數器（`health-check.ps1` 已內建）補足，並告訴使用者原因。不要嘗試繞過。
3. CPU 很高但工作管理員前幾名都很低時，代表負載被大量小程序分攤。看 `health.json` 的 `cpu.topProcesses`（依程式名稱合併）和 `duplicateProcesses`（同一個指令重複啟動 4 次以上）。
4. 解讀規則與常見誤判見 [references/zh-TW/health-check-guide.md](references/zh-TW/health-check-guide.md)。
5. 記憶體問題（已認可快滿、可用記憶體很少、電腦卡）跑 `scan-memory.ps1`。`health-check.ps1` 會沿用 30 分鐘內的 `memory.json`，沒有時會用不取樣的快速模式補跑一次（不含洩漏偵測）。依 `findings` 的順序向使用者說明「是誰、佔多少、為什麼是問題、建議做法、需要使用者做什麼」，預估可釋放量要標明是估計值。
6. **結束任何程序之前**（包括孤兒程序、殘留的 bash／node／python）：先確認是誰的、是否有人在用。AI agent session（Claude、Codex、Gemini 等）、開發伺服器、編輯器可能是使用者或其他 agent 正在用的，`scan-memory.ps1` 會在結論中標註「可能有人在使用」。只把命令列、啟動時間、可能來源列給使用者，由使用者決定並自己結束；不要替使用者結束程序，也不要執行 `wsl --shutdown` 或修改 `.wslconfig`、分頁檔設定。

### 6. HTML 總整報告

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build-report.ps1 -SessionDir $S
```

產生 `report.html`：單一檔案、完全離線、支援深色模式和列印。報告語言依上面「語言」的規則決定（通常沿用工作階段的語言）。內容包括：

1. 摘要：各磁碟開始時與現在的可用空間、紀錄中的釋放量、動作數、健檢發現數。
2. 清理與變更紀錄：每一筆的時間、指令、實測釋放量、結果、還原方式、明細檔。
3. 略過與待決定的項目。
4. 健康檢查的發現與關鍵數據。
5. 檔案整理的去向統計。
6. 掃描摘要（含依通則找到的項目，以及 git 專案與 worktree 的判斷）。
7. 溯源方式：每個紀錄檔的用途與 SHA256，以及各種還原方式。

用瀏覽器打開報告確認能正常顯示後，把路徑告訴使用者。報告含本機路徑與檔名，提醒使用者分享前先檢查。

### 7. 收尾回報

用使用者的語言說明：

- 做了哪些事（指令、檔案），各釋放多少（實測）。
- 為什麼這樣做；哪些估計和實際不同，原因是什麼。
- 還沒做的、被跳過的、需要使用者自己處理的事（附步驟）。
- 報告與紀錄檔的位置，以及怎麼還原。

## 參考資料

- [references/zh-TW/safety-rules.md](references/zh-TW/safety-rules.md)：確認關卡與禁止事項
- [references/zh-TW/cleanup-catalog.md](references/zh-TW/cleanup-catalog.md)：各清理位置的風險、方法與陷阱
- [references/zh-TW/health-check-guide.md](references/zh-TW/health-check-guide.md)：健檢項目的解讀
- [references/zh-TW/powershell-pitfalls.md](references/zh-TW/powershell-pitfalls.md)：撰寫與執行腳本時的陷阱
- [references/zh-TW/prior-art.md](references/zh-TW/prior-art.md)：參考過的開源專案與官方文件
