[English](README.md) | 繁體中文

# pc-cleanup-skill

給 Claude Code 使用的 Windows 電腦清理與健康檢查 skill。它會先完整掃描、分級列出建議，**每一個會改動電腦的步驟都先徵求你的確認**，所有動作都有紀錄可以溯源、可以還原，最後產生一份 HTML 總整報告。

文件與腳本輸出都支援繁體中文與英文（見下方「語言」）。

## 功能

| 階段 | 內容 |
|---|---|
| 掃描（唯讀） | 磁碟與記憶體概況、暫存／快取（涵蓋所有瀏覽器設定檔、通訊軟體與開發工具；npm／pip／uv／pnpm／go 用官方指令查實際位置；會辨識 junction 實際所在磁碟、程式是否使用中）、所有固定磁碟（含 C 槽）的大型檔案與資料夾大小、系統層項目（Windows.old、休眠檔／分頁檔、還原點、WinSxS、當機傾印等，需要管理員的值標成「需要管理員才能查看」而不會失敗）、已安裝程式與最後使用線索、開機啟動項與排程；用通則找快取、程式舊版本與大型資料（不需要逐一記住每個程式）；git 專案的大小、可重建的專案產物與最後修改時間（只看檔案系統，完全不執行 git、不讀 `.git` 裡的內容，是否已推送由你自己用 git 確認；預設只掃常見的開發資料夾，不掃下載、桌面、OneDrive、暫存、AppData） |
| 分級建議 | A 類低風險快取、B 類要你判斷（虛擬機、模擬器、遊戲、舊環境、程式舊版本、自己用 git 確認過的 git 專案與專案產物）、C 類需系統管理員或只能你自己做 |
| 清理 | 試跑 → 確認 → 執行；能進資源回收筒就不永久刪除；用官方指令與官方解除安裝程式 |
| 檔案整理 | 依類型＋主題產生預覽、敏感檔集中並提醒、重複檔以 SHA256 判斷；附還原腳本 |
| 健康檢查 | CPU 拆解到程式層級、記憶體、SSD 健康、系統磁碟剩餘空間過低、效能設定（電源計畫、儲存空間感知、非微軟服務、TRIM、磁碟最佳化排程、背景應用程式；只給建議，不修改設定）、電池健康度、裝置、Defender、非預期關機、藍色畫面、Windows Update 錯誤碼解讀、重複啟動的殘留程序；可搭配 computer use 檢視工作管理員 |
| HTML 總整報告 | 清理前後磁碟空間、每個動作的指令／實測釋放量／還原方式、健檢發現、整理統計、所有紀錄檔的 SHA256 |

## 桌面版（預覽）

[`app/`](app/README.md) 是用同一套腳本做成的 Windows 獨立程式，包含三種用法：
- 不需要 AI 的清理精靈。
- 可選的 AI 助理：Claude、ChatGPT、Gemini、Grok、Ollama、LM Studio。
- MCP server 模式（`pc-cleanup.exe --mcp`）。

任何改動仍然要經過 Windows 確認視窗。git 專案掃描與通則掃描目前還沒有放進桌面版的畫面，可以透過 skill、腳本，或讓 agent 經 MCP／命令列呼叫（`scan_git_projects`、`scan_app_data`）使用。建置好的版本會以 GitHub Release 草稿發佈。

## 安裝

**方法一：Claude Code plugin marketplace**

```
/plugin marketplace add ChiJiun/pc-cleanup-skill
/plugin install pc-cleanup@pc-cleanup-skill
```

**方法二：手動複製**

把 `skills/pc-cleanup` 整個資料夾複製到 `%USERPROFILE%\.claude\skills\`。

### 從 windows-pc-cleanup 升級

這個專案原本叫 `windows-pc-cleanup-skill`，現在 plugin 和 skill 都改名為 `pc-cleanup`。裝過舊 plugin 的話，先移除舊 plugin 與舊 marketplace，再安裝新的。在終端機執行：

```
claude plugin uninstall windows-pc-cleanup@windows-pc-cleanup-skill
claude plugin marketplace remove windows-pc-cleanup-skill
claude plugin marketplace add ChiJiun/pc-cleanup-skill
claude plugin install pc-cleanup@pc-cleanup-skill
```

- 第一個指令如果說 plugin 沒有安裝，直接執行第二個：移除舊 marketplace 時會一併移除從它安裝的 plugin。當初安裝在專案範圍的話，第一個指令要加 `--scope project`。
- 完成後重新啟動 Claude Code，或在已經開著的工作階段執行 `/reload-plugins`。
- 手動複製的話，刪除 `%USERPROFILE%\.claude\skills\windows-pc-cleanup`，改複製 `skills/pc-cleanup`。兩個資料夾都在時，兩個 skill 都會載入。
- `%USERPROFILE%\PCCleanup` 裡的工作階段資料夾與紀錄會保留，仍可使用。桌面版不受影響：程式名稱、設定與 MCP server 名稱 `windows-pc-cleanup` 都沒有改，不用重新連結。

### 其他 AI agent（MCP／命令列）

桌面版的 `pc-cleanup.exe` 也可以當成 MCP server（`pc-cleanup.exe --mcp`），給 Claude Desktop、Claude Code、OpenAI Codex CLI、Cursor、VS Code／GitHub Copilot 等 MCP 用戶端使用；不支援 MCP 的 agent 可以用輸出 JSON 的主控台命令列工具（`pc-cleanup-cli.exe`）。各 agent 的設定方式、逾時設定與安全說明見 [docs/agent-integration.zh-TW.md](docs/agent-integration.zh-TW.md)。

任何改動都要在 Windows 確認視窗按下「確定」。MCP 與 CLI 模式的工具結果**不會遮蔽**：本機路徑與檔名會原樣交給 MCP 用戶端。

## 使用

在 Claude Code 中直接說，例如：

- 「幫我清理電腦，釋放磁碟空間，動工前先跟我確認」
- 「整理我的下載資料夾」
- 「檢查電腦健康，看工作管理員有沒有異常」

也可以單獨執行腳本（都在 `skills/pc-cleanup/scripts/windows/`）：

```powershell
$S = powershell -ExecutionPolicy Bypass -File scripts\windows\new-session.ps1 -Lang zh-TW
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-cleanup-targets.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-large-items.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-system-items.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-installed-apps.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-app-data.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-git-projects.ps1 -SessionDir $S   # 只看檔案系統，不執行 git
powershell -ExecutionPolicy Bypass -File scripts\windows\scan-dev-artifacts.ps1 -SessionDir $S  # 建置產物、AI 工具工作區、大型映像；不執行 git
powershell -ExecutionPolicy Bypass -File scripts\windows\health-check.ps1 -SessionDir $S
powershell -ExecutionPolicy Bypass -File scripts\windows\build-report.ps1 -SessionDir $S
```

會改動檔案的腳本（`clean-old-files.ps1`、`clear-folder.ps1`、`organize-apply.ps1`、`organize-undo.ps1`）**不加 `-Apply` 只會試跑**。沒有任何腳本會刪除整個 git 專案。

## 語言

- Claude 會用你的語言回答，並在建立工作階段時對 `new-session.ps1` 傳入對應的 `-Lang`；之後同一個工作階段的腳本會自動沿用。
- 所有腳本都接受 `-Lang zh-TW` 或 `-Lang en`，控制腳本輸出訊息與 HTML 報告的語言。沒有指定時，依序採用：
  1. 環境變數 `PCC_LANG`（例如 `$env:PCC_LANG = 'en'`）
  2. 工作階段 `baseline.json` 裡記錄的語言（由 `new-session.ps1 -Lang` 寫入）
  3. 系統介面語言（`zh*` 用 `zh-TW`，其他用 `en`）
- 檔案整理規則有兩份：`assets/organize-rules.default.json`（中文資料夾名稱，例如「文件」「圖片」）和 `assets/organize-rules.en.json`（英文資料夾名稱，例如 Documents、Images）。沒有用 `-RulesFile` 指定時依語言自動選擇。
- skill 本身以英文的 `SKILL.md` 為主，繁中對照版是 [SKILL.zh-TW.md](skills/pc-cleanup/SKILL.zh-TW.md)；參考文件的繁中版在 [`references/zh-TW/`](skills/pc-cleanup/references/zh-TW/)。

## 溯源與還原

- 每個工作階段的資料都在 `%USERPROFILE%\PCCleanup\<時間>\`。
- `actions.jsonl`：每個動作一行，記錄時間、指令、對象、實測釋放量、結果、還原方式。
- `clean-old-files-*.log`、`organize-plan-*.csv`、`organize-log-*.csv`：逐檔明細。
- 檔案整理另外在整理目標底下留一份紀錄資料夾（含 `organize-undo.ps1`；資料夾名稱由規則檔的 `logFolder` 決定，中文規則為 `_整理紀錄`，英文規則為 `_organize-logs`），工作階段資料夾被刪也能還原。
- 整理紀錄 CSV 中送進資源回收筒的項目，`Final` 欄標記為語言無關的 `(RecycleBin)`；`organize-undo.ps1` 仍可讀取舊版紀錄的 `(資源回收筒)` 標記。
- `report.html` 列出所有紀錄檔的 SHA256，可以用來確認紀錄沒有被改過。

> 報告與紀錄含本機路徑和檔名，分享前請先檢查。

## 需求

- Windows 10 / 11
- Windows PowerShell 5.1 或 PowerShell 7
- 大部分功能不需要系統管理員權限

## 開發

```powershell
powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1
```

測試只在暫存資料夾中進行，不會動到你的檔案。腳本必須存成 **UTF-8 with BOM**（測試會檢查）。測試也會檢查 skill、外掛與桌面版的版本號一致（`common.ps1`、`.claude-plugin/plugin.json`、`app/package.json`、`app/src-tauri/tauri.conf.json`、`app/src-tauri/Cargo.toml`），改版時要一起改。

桌面版前端另有單元測試：`cd app && pnpm test`。

## 參考

設計時參考了 BleachBit、WinDirStat、FluentCleaner、sifty、kondo、npkill、幾個 macOS 清理 skill，以及 Playwright、JetBrains、Ollama 與 Microsoft 的官方清理說明，詳見 [prior-art.md](skills/pc-cleanup/references/zh-TW/prior-art.md)。

## 授權

MIT
