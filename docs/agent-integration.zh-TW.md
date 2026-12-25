# 把 Windows PC Cleanup 連接給 AI agent 使用

[English](agent-integration.md) | 繁體中文

agent 有三種方式可以使用這個工具，選你的 agent 支援的第一種：

| 方式 | 適用 | 需要 |
|---|---|---|
| **Skill**（PowerShell 腳本＋說明） | Claude Code | 這個 repo，以 plugin 安裝 |
| **MCP server**（`pc-cleanup.exe --mcp`） | Claude Desktop、Claude Code、OpenAI Codex CLI、Cursor、VS Code／GitHub Copilot，以及任何 stdio MCP 用戶端 | 桌面版（`pc-cleanup.exe`） |
| **命令列**（`pc-cleanup-cli.exe`）或直接呼叫 PowerShell 腳本 | 不支援 MCP、但能執行指令的 agent | Release 中的 `pc-cleanup-cli.exe`，或這個 repo |

透過 MCP 與命令列時，**會改動電腦的動作都會在這台電腦跳出 Windows 確認視窗**，要由人按下「確定」才會執行（直接呼叫 PowerShell 腳本沒有確認視窗）。確認視窗能防什麼、不能防什麼，見[安全說明](#安全說明)。

下面範例中的 `C:\path\to\pc-cleanup.exe` 請換成實際路徑。桌面版的「設定 → MCP」會顯示這個路徑，以及可以直接貼上的 JSON 片段。

## Claude Code

### Skill（plugin marketplace）

在 Claude Code 裡輸入：

```
/plugin marketplace add ChiJiun/windows-pc-cleanup-skill
/plugin install windows-pc-cleanup@windows-pc-cleanup-skill
```

在終端機的對應指令是 `claude plugin marketplace add ChiJiun/windows-pc-cleanup-skill` 與 `claude plugin install windows-pc-cleanup@windows-pc-cleanup-skill`。安裝 id 的格式是 `<plugin 名稱>@<marketplace 名稱>`，兩個名稱都來自 [`.claude-plugin/marketplace.json`](../.claude-plugin/marketplace.json)（`claude plugin validate .` 驗證通過）。安裝後 skill 名稱是 `windows-pc-cleanup:windows-pc-cleanup`。

不用 marketplace 的話，把 `skills/windows-pc-cleanup` 整個資料夾複製到 `%USERPROFILE%\.claude\skills\`。

來源：<https://code.claude.com/docs/en/plugin-marketplaces>、<https://code.claude.com/docs/en/plugins/marketplace-reference>

### MCP server

```powershell
claude mcp add --transport stdio --scope user windows-pc-cleanup -- "C:\path\to\pc-cleanup.exe" --mcp
```

`--` 之後的內容會原封不動交給 server，所以 `--mcp` 會傳給 `pc-cleanup.exe`。`--scope` 可以是 `local`（預設，只有目前專案）、`project`（寫進專案的 `.mcp.json`）或 `user`（所有專案）。`local` 與 `user` 的設定都存在 `~/.claude.json`。用 `claude mcp list` 確認。

專案範圍的 `.mcp.json`：

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

skill 與 MCP server 擇一即可；skill 直接執行同一套腳本。

來源：<https://code.claude.com/docs/en/mcp>

## Claude Desktop

**一鍵連結**：在桌面版開啟「設定 → 加入 Claude Desktop」。會先跳確認視窗、備份 `claude_desktop_config.json`，再加入項目。完成後重新啟動 Claude Desktop。

**手動設定**：在 Claude Desktop 開啟「Settings → Developer → Edit Config」（檔案在 `%APPDATA%\Claude\claude_desktop_config.json`；Microsoft Store 版放在套件資料夾裡，一鍵連結會自動找到），加入：

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

`mcpServers` 底下原有的其他項目要保留。完全結束 Claude Desktop 後再開啟。server 的紀錄在 `%APPDATA%\Claude\logs\mcp-server-windows-pc-cleanup.log`。

來源：<https://modelcontextprotocol.io/docs/develop/connect-local-servers>

## OpenAI Codex CLI

加到 `~/.codex/config.toml`（或受信任專案的 `.codex/config.toml`）：

```toml
[mcp_servers.windows-pc-cleanup]
command = 'C:\path\to\pc-cleanup.exe'
args = ["--mcp"]
# Codex 預設每個工具呼叫只等 60 秒；大型掃描可能要數分鐘
tool_timeout_sec = 900
```

單引號是 TOML 的字面字串，反斜線不用跳脫。也可以在終端機執行 `codex mcp add windows-pc-cleanup -- "C:\path\to\pc-cleanup.exe" --mcp`，再到產生的設定區塊補上 `tool_timeout_sec`。

來源：<https://learn.chatgpt.com/docs/extend/mcp?surface=cli>（舊網址 `developers.openai.com/codex/mcp` 會轉址到這裡；2026-12 查證）

## Cursor

在專案建立 `.cursor/mcp.json`，或建立 `~/.cursor/mcp.json` 讓所有專案都能用：

```json
{
  "mcpServers": {
    "windows-pc-cleanup": {
      "type": "stdio",
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

來源：<https://docs.grok.com/build/agents-window/mcp>（Cursor 的說明文件；`cursor.com/docs/mcp` 目前會轉址到這裡；2026-12 查證）

## VS Code／GitHub Copilot

工作區的 `.vscode/mcp.json` 最上層用 `servers`：

```json
{
  "servers": {
    "windows-pc-cleanup": {
      "type": "stdio",
      "command": "C:\\path\\to\\pc-cleanup.exe",
      "args": ["--mcp"]
    }
  }
}
```

也可以在命令選擇區執行「MCP: Add Server」。目前的 VS Code 文件把 `.vscode/mcp.json` 稱為編輯器管理的格式，新設定建議改用 Copilot 的檔案：工作區根目錄的 `.mcp.json`，或 `~/.copilot/mcp-config.json`。這兩個檔案最上層用 `mcpServers`，欄位一樣是 `type`、`command`、`args`。

來源：<https://code.visualstudio.com/docs/agents/reference/mcp-configuration>

## 其他 MCP 用戶端

能啟動 **stdio** MCP server 的用戶端都可以用：

- 指令：`pc-cleanup.exe` 的完整路徑
- 參數：`--mcp`（可加 `--lang en` 或 `--lang zh-TW` 指定工具說明與訊息的語言；預設依桌面版設定或 Windows 顯示語言）
- 不需要環境變數、網路或 API key

給用戶端開發者的協定細節：

- 支援協定版本 2025-11-25、2025-06-18、2025-03-26、2024-11-05（initialize 交握）。要求不支援的版本時回應最新版本。`initialize` 之前除了 `ping` 以外的要求都會以 `-32600` 拒絕。新式用戶端送 `server/discover` 探測時，不論是否已 `initialize` 都會收到 `-32601`（method not found），依規格它會改用 `initialize`。request 的 `id` 必須是字串或數字，`null` 會以 `-32600` 拒絕。
- 工具清單和桌面版共用，新增的工具會自動出現。會改動電腦的工具（有 `apply` 參數）標成 `readOnlyHint: false, destructiveHint: true`；其他工具標成 `readOnlyHint: true`（只讀取，或只寫入本程式自己的工作階段資料夾）。`log_action` 是例外：它沒有 `apply`，不刪除也不搬移任何檔案，但會把呼叫端給的文字寫進使用者之後看的報告，所以標成 `readOnlyHint: false, destructiveHint: false`，不會被標示為唯讀。這些標示只是給用戶端的提示；用戶端呼叫工具前要不要先問使用者，由用戶端自己決定，本程式無法保證。
- 目前的工具（說明與參數 schema 用 `tools/list` 或 `pc-cleanup-cli.exe list-tools` 查看）：
  - 唯讀掃描：`scan_overview`、`scan_cleanup_targets`、`scan_large_items`、`scan_system_items`、`scan_installed_apps`、`scan_dev_artifacts`、`scan_git_projects`、`scan_app_data`、`scan_startup`、`health_check`、`scan_memory`、`measure_free`。`scan_git_projects`（git 專案、大小與可重建的專案產物；參數 `roots`、`maxDepth`、`recentDays`）不執行 git、不讀 `.git` 裡的內容，所以**不判斷專案是否已推送，要請使用者自行確認**。`scan_app_data`（用通則找 `AppData` 與使用者資料夾裡的快取、舊版本與大型資料夾；參數 `top`、`unusedDays`）對已知程式在 `Hint` 附上官方清理方式。`scan_dev_artifacts`、`scan_git_projects`、`scan_app_data` 列出的項目都不能用 `clear_folder`／`clean_old_files` 清理。路徑參數在開啟任何檔案或執行任何動作之前，會先只用字串檢查：所有路徑參數都必須是本機磁碟上的完整路徑，例如 `C:\Users\me\Code`。UNC（`\\主機\分享`、`//主機/分享`）、`\\?\`／`\\.\` 形式、相對路徑，以及含 `? * " < > |` 字元或在磁碟代號以外還有 `:` 的路徑（NTFS 替代資料流，例如 `C:\x:ads`、`C:\x::$DATA`），都會讓呼叫失敗。`roots`、`root`（`organize_plan`）、`plan`、`quarantineDir`（`organize_apply`）、`log`（`organize_undo`）也不能含 `~`（8.3 短檔名）；`plan`、`quarantineDir`、`log` 中屬於工作階段資料夾本身路徑的 `~` 不算，因為這個資料夾由程式決定（使用者名稱含 `~` 時它也會含 `~`）。`clear_folder`／`clean_old_files` 的 `path` 可以含 `~`，因為它只有在字串和 `scan_cleanup_targets` 列出的項目相符時才會被開啟。`plan` 必須是目前工作階段資料夾的直接子項目，`log` 必須在工作階段資料夾內，這兩項同樣在開啟檔案前用字串確認。`<user>`、`<computer>` 代稱會先換回真實名稱；使用者名稱有兩個可能時，程式只對本機磁碟區上、路徑中沒有連結的路徑檢查哪一個存在，這一步同樣不會經網路開啟任何路徑。腳本之後還會再檢查磁碟是本機固定磁碟（網路磁碟機代號在 `scan_large_items`、`scan_dev_artifacts`、`scan_git_projects` 會略過並列出，在 `organize_plan` 會拒絕），以及路徑上的 junction 沒有指到別處。
  - 工作階段與報告（只寫入工作階段資料夾）：`start_session`、`organize_plan`、`build_report`、`log_action`。
  - 會改動電腦（有 `apply`，會跳確認視窗）：`clear_folder`、`clean_old_files`、`organize_apply`、`organize_undo`。
  - 路徑參數的其他限制（方向都是寧可拒絕；被拒絕時不會開啟那個路徑）：
    - `clear_folder`／`clean_old_files` 的 `path` 要用 `scan_cleanup_targets` 結果中該項目 `RealPath`（或 `Path`）的**原字串**。比對時只有大小寫與結尾的 `\` 可以不同；把 `\` 換成 `/`、改寫成 8.3 短檔名或長檔名、加上 `\\?\` 前綴，都會被當成「不在清單裡」，即使指的是同一個資料夾。
    - `clear_folder`、`clean_old_files`、`organize_apply` 只能處理目前工作階段裡已有的清單或計畫。還沒有工作階段時（MCP：這次連線還沒執行過需要工作階段的工具；CLI：沒有帶 `--session`）會直接回錯誤，不會建立新的工作階段；請先在同一個工作階段執行 `scan_cleanup_targets` 或 `organize_plan`。
    - `quarantineDir` 中可以含 `~` 的只有「工作階段資料夾本身的路徑」這一段。整理資料夾自己的路徑含 `~` 時（例如使用者資料夾名稱含 `~`），放在整理資料夾底下的 `quarantineDir`（如 `<root>\_quarantine`）會被拒絕；請改用工作階段資料夾底下的資料夾，或省略 `quarantineDir`（要移除的項目改送資源回收筒）。
    - 整理計畫的來源與目的地、整理紀錄中要搬回的項目、`quarantineDir`，在磁碟代號以外都不能有 `:`。計畫的搬移目的地如果經過指向整理資料夾以外的 junction 或符號連結資料夾（例如你自己把 `<root>\圖片` 做成指到另一顆磁碟的 junction），整份計畫會被拒絕，錯誤訊息會說明是連結造成的。
    - `<user>` 代稱有兩個可能的名稱（登入名稱與使用者資料夾名稱不同）時，程式只在下列條件都成立時檢查哪一個路徑存在：磁碟代號對應到一般的本機磁碟區，而且路徑上每一段都不是連結或 reparse point。網路磁碟機、`subst` 建立的磁碟代號、RAM disk、VeraCrypt 等非一般磁碟區的磁碟代號，以及經過 junction、符號連結或其他 reparse point（例如 OneDrive「檔案隨選」中顯示為 reparse point 的項目）的路徑都不檢查，直接用登入名稱。這種情況下如果使用者資料夾名稱和登入名稱不同，請改傳真實的完整路徑，或用 `%USERPROFILE%`。
- 工具在背景執行；執行期間仍會回應 `ping` 與處理 `notifications/cancelled`。被取消的呼叫不會收到回應，但已經開始的 PowerShell 步驟會執行完畢。
- 呼叫帶有 `_meta.progressToken` 時，工具執行期間每 10 秒送一次 `notifications/progress`。**逾時請設長一點**：`scan_large_items`、`scan_installed_apps`、`scan_dev_artifacts`、`scan_app_data` 可能要數分鐘，`health_check` 約 30 秒到數分鐘。
- 結果中的 `[data]` 超過 20,000 字元會截斷並加上 `[data truncated ...]` 說明；完整結果留在工作階段資料夾。
- 工具有執行時，結果的 `_meta.errorLines` 是腳本輸出的錯誤行數（整數，`0` 表示沒有；不等於受影響的項目數），意義和命令列輸出的 [`errorLines`](#pc-cleanup-cliexe命令列) 相同。大於 0 時，文字結果的最前面會多一句說明（例如「[注意] 腳本回報了 2 個錯誤，結果可能不完整……」）。`isError` 的判斷不受影響：`isError: false` 只表示腳本正常結束，`errorLines` 大於 0 時，結果可能不完整或不正確，要看輸出中以 `ERROR:` 開頭的行。工具沒有執行就回錯誤時（例如路徑參數不合格）沒有 `_meta`。這個數字放在 `_meta` 而不放 `structuredContent`，是因為有些用戶端看到 `structuredContent` 就不把文字結果交給模型。
- stdout 只會輸出以換行分隔的 JSON-RPC 訊息。

## 不支援 MCP 的 agent

### `pc-cleanup-cli.exe`（命令列）

`pc-cleanup-cli.exe` 是主控台程式，和 MCP 用同一套工具，輸出一個 JSON 物件到 stdout，不會開啟程式視窗。可以從 Release 下載 `windows-pc-cleanup-<版本>-cli-x64.exe` 後改名（安裝檔也會把同一個檔案以 `pc-cleanup-cli.exe` 裝在 `pc-cleanup.exe` 旁邊），或在 `app/src-tauri` 執行 `cargo build --release --bin pc-cleanup-cli` 自行建置。

```powershell
# 列出工具與參數 schema；"mutating": true 代表會改動電腦
pc-cleanup-cli.exe list-tools --lang zh-TW

# 唯讀工具直接執行
pc-cleanup-cli.exe scan_overview --arg top=5

# 用 JSON 傳參數：從檔案、直接寫在指令裡，或從 stdin
pc-cleanup-cli.exe scan_large_items --json-file args.json
pc-cleanup-cli.exe scan_large_items --json '{"minSizeMB":500}'   # PowerShell 7.3 以上、cmd、Bash
'{"minSizeMB":500}' | pc-cleanup-cli.exe scan_large_items --json -
```

- `--arg 鍵=值` 設定一個參數；值能解析成 JSON 就用 JSON（`true`、`5`、`["D:\\"]`），否則當成字串（方便傳 Windows 路徑）。`--arg` 會覆蓋 `--json` 裡同名的參數。
- 輸出：`{"ok", "tool", "cancelled", "exitCode", "errorLines", "output", "data", "sessionDir"}`；工具沒有執行就回錯誤時（例如路徑參數不合格、還沒有可用的清單或計畫）是 `{"ok": false, "tool", "cancelled": false, "error", "sessionDir"}`；命令列參數錯誤時是 `{"ok": false, "error", "usage"}`。`data` 不會截斷，大型掃描的輸出可能很長。
- `errorLines` 是 `output` 裡以 `ERROR: ` 開頭的行數，也就是腳本輸出了幾行錯誤（整數，`0` 表示沒有）。行數不等於受影響的項目數：同一個原因可能產生多行。`ok: true` 只表示腳本正常結束（結束代碼 `0`）；`errorLines` 大於 0 時，結果可能不完整或不正確，要看 `output`。它不影響 `ok` 與結束代碼。工具沒有執行就回錯誤，以及命令列參數錯誤的那兩種輸出沒有這個欄位。只看行首的標記：一般輸出中間出現「ERROR」字樣不會算進去，但 `log_action` 會照印你傳入的文字，文字中若有以 `ERROR: ` 開頭的行也會被算進去。`start_session` 的 `output` 只有資料夾路徑，所以一律是 `0`。
- `errorLines` 是 `0` 也不代表工具真的做了事。會改動電腦的工具在沒有做任何事時也可能回 `ok: true`，例如：`clear_folder` 發現相關程式正在執行而中止、`organize_apply` 的項目全部失敗、`clean_old_files` 的檔案全部被略過。這些情況由腳本自己處理，通常不會出現 `ERROR:` 行。請讀 `output` 裡的實際數量（釋放的大小、成功／失敗／略過的個數）；`organize_apply` 還可以看 `data.logFile` 指到的紀錄檔，每一項各有 `Status`。MCP 也一樣。
- `sessionDir` 是這次執行使用或建立的工作階段資料夾；沒有的時候是 `null`。
  - 除了 `start_session`，只要帶了有效的 `--session`，`sessionDir` 就是那個資料夾，不論工具有沒有用到它、成功或回錯誤（包含路徑參數不合格而被拒絕）。回傳的是正規化後的路徑，大小寫與結尾的 `\` 可能和你帶入的不同，比對時請不要直接比字串。`start_session` 一律建立新的工作階段並回傳它的資料夾，不沿用 `--session` 指定的那一個。
  - 沒帶 `--session` 時，下列情況是 `null`：`measure_free`、`organize_undo`（不使用工作階段），以及在建立工作階段之前就被拒絕的呼叫（路徑參數不合格，或 `clear_folder`／`clean_old_files`／`organize_apply` 還沒有清單或計畫可用）。
- 回錯誤不代表 `sessionDir` 一定是 `null`：有些檢查在工作階段建立之後才做。例如 `log_action` 沒帶 `--session`、又缺少必填的 `category` 或 `action` 時，會回錯誤（結束代碼 `1`），`sessionDir` 是剛建立的資料夾，磁碟上也會留下這個只有 `baseline.json` 的工作階段資料夾。
- 結束代碼：`0` 成功、`1` 工具執行失敗、`2` 參數錯誤、`3` 使用者在確認視窗按了取消。
- 會改動電腦的工具一樣會跳確認視窗，沒有任何旗標可以略過；`pc-cleanup-cli.exe` 會等到有人回應才結束。

**工作階段。** 每次執行都是獨立的程序。沒有加上 `--session <sessionDir>`（前一次結果中的 `sessionDir`）或 `--session latest` 時，各工具的行為分三種：

- `start_session`、各種掃描（`measure_free` 除外）、`health_check`、`organize_plan`、`build_report`、`log_action`：**每次執行都會在 `%USERPROFILE%\PCCleanup` 底下建立新的工作階段資料夾**，結果中的 `sessionDir` 就是它。
- `measure_free`、`organize_undo`：不使用工作階段，不會建立資料夾。
- `clear_folder`、`clean_old_files`、`organize_apply`：只能處理既有工作階段裡的清單或計畫，所以**不會建立工作階段**，直接回錯誤（結束代碼 `1`，`"sessionDir": null`，訊息是 `Run scan_cleanup_targets first.`、`Run organize_plan first.` 或 `Only organize-plan-*.csv files in the current session ...`）。這裡列的是 `--lang en` 時的文字；訊息的語言跟著 `--lang`，沒有指定時依桌面版設定或 Windows 顯示語言，文字也可能隨版本調整。要判斷結果請看結束代碼、`ok` 與 `sessionDir`，不要比對訊息字串。

`clear_folder`／`clean_old_files` 只接受**同一個工作階段**中 `scan_cleanup_targets` 列出的資料夾，`organize_apply` 只接受同一個工作階段中 `organize_plan` 產生的計畫，所以前後兩次呼叫要帶同一個 `--session`。`--session latest` 只依資料夾名稱選最新的一個工作階段資料夾（要有 `baseline.json`），可能是桌面版留下的；選到的那一個如果不能用（例如它是指到工作階段資料夾外面的連結），會回錯誤，**不會**退回較舊的工作階段。建議用明確路徑。明確指定的 `--session` 必須是工作階段資料夾內的完整路徑，`--json-file` 必須是本機磁碟區上已存在的檔案（相對路徑以目前資料夾為準），不能是 UNC、`\\?\`／`\\.\` 路徑、網路磁碟機，或經過 junction、符號連結的路徑；兩者都在開啟檔案前先檢查。

`--json-file` 被拒絕的常見原因（訊息是 `--json-file must be an existing file on a local drive ...`）：

- 路徑上任何一段（含檔案本身）是連結或 reparse point 就不讀：junction、符號連結，以及其他帶 reparse 屬性的項目，例如 OneDrive「檔案隨選」中顯示為 reparse point 的 placeholder。放在 OneDrive，或已經移到 OneDrive 的「文件」「桌面」底下的檔案因此可能被拒絕。
- 磁碟代號必須對應到一般的本機磁碟區。網路磁碟機、`subst` 建立的磁碟代號、RAM disk、VeraCrypt 等掛載出來的磁碟代號都不接受（BitLocker、Dev Drive、VHD、儲存空間、USB 磁碟是一般磁碟區，可以用）。
- 不接受 `\x`（目前磁碟的根目錄）與 `C:x`（磁碟代號後接相對路徑）這兩種寫法。

遇到這些情況請改用 `--json '<JSON>'`、從 stdin 傳入（`--json -`）或 `--arg`，或把檔案放到本機磁碟的一般資料夾。這些限制不會放寬：檢查在開啟檔案之前進行，目的是不讓呼叫端給的路徑經 SMB 連到其他電腦。

**從 Windows PowerShell 5.1 呼叫時。** 以下是 PowerShell 本身的行為，不是這個工具的問題：

- PowerShell 5.1 啟動程式時會吃掉 `--json '...'` 裡的雙引號，請改用 `--json-file` 或 `--arg`。
- 用管線把文字傳給程式時會用 `$OutputEncoding` 編碼，5.1 預設是 US-ASCII，非 ASCII 字元（例如中文資料夾名稱）會變成 `?`。請優先用 `--json-file`（以 UTF-8 讀取）或 `--arg`，或先設定 `$OutputEncoding = [Text.UTF8Encoding]::new($false)`。
- PowerShell 用 `[Console]::OutputEncoding` 解讀程式的輸出。這個工具輸出 UTF-8；主控台字碼頁不是 UTF-8 時，擷取輸出前（例如 `$r = pc-cleanup-cli.exe list-tools | ConvertFrom-Json`）請先設定 `[Console]::OutputEncoding = [Text.Encoding]::UTF8`，否則中文會變成亂碼。

**`pc-cleanup.exe --cli`。** 桌面版也接受 `--cli` 之後的同一套指令（`--cli` 必須是第一個參數）。它的 release 版是 Windows 視窗程式，所以**直接執行或把輸出指派給變數時，PowerShell 不會等它結束，也拿不到結束代碼**（`$o = pc-cleanup.exe --cli ...` 會立刻返回，`$o` 是空的）。只有把輸出接到管線（`pc-cleanup.exe --cli list-tools | Out-String`）、用 `Start-Process -Wait -RedirectStandardOutput`，或由以導向輸出方式啟動它的程式呼叫時，輸出與結束代碼才可靠。agent 請改用 `pc-cleanup-cli.exe`。

### 直接呼叫 PowerShell 腳本

能執行 PowerShell 的 agent 也可以依照 [SKILL.zh-TW.md](../skills/windows-pc-cleanup/SKILL.zh-TW.md)，直接呼叫 `skills/windows-pc-cleanup/scripts/` 裡的腳本。會改動檔案的腳本要加 `-Apply` 才會執行，否則只試跑。**這條路沒有確認視窗**，「每次改動前先詢問」只靠 agent 遵守 SKILL.md。需要確認視窗時請用 `pc-cleanup-cli.exe` 或 MCP。

## 安全說明

- **確認視窗**：MCP、CLI 與桌面版中每個 `apply: true` 的呼叫，都會跳出 Windows 確認視窗，列出實際的資料夾或計畫；預設按鈕是「取消」。視窗會註明要求來自 MCP 用戶端或命令列。確認視窗防的是模型誤判要清理的東西，**不能**防範能在這台電腦任意執行指令的 agent：那樣的 agent 不透過這個工具也能刪檔或操作畫面。
- **範圍檢查**由程式強制，不依賴 agent：`clear_folder`／`clean_old_files` 只接受 `scan_cleanup_targets` 列出的資料夾；整理計畫與紀錄必須在工作階段資料夾內。
- **MCP 與 CLI 模式不會遮蔽。** 桌面版的 AI 聊天在送到雲端模型前，可以遮蔽使用者名稱、路徑、電腦名稱與電子郵件地址；這只在內建聊天中生效。**MCP 與 CLI 模式下，工具結果（本機路徑、檔名、程式清單）會原樣交給 MCP 用戶端或呼叫的程式**，再由它送給它使用的模型。請選擇你信任、可以處理這些資料的 agent 與模型。
- 報告與紀錄含有本機路徑與檔名，分享前請先檢查。
