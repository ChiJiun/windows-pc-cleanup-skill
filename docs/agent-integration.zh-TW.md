# 把 Windows PC Cleanup 連接給 AI agent 使用

[English](agent-integration.md) | 繁體中文

agent 有三種方式可以使用這個工具，選你的 agent 支援的第一種：

| 方式 | 適用 | 需要 |
|---|---|---|
| **Skill**（PowerShell 腳本＋說明） | Claude Code | 這個 repo，以 plugin 安裝 |
| **MCP server**（`pc-cleanup.exe --mcp`） | Claude Desktop、Claude Code、OpenAI Codex CLI、Cursor、VS Code／GitHub Copilot，以及任何 stdio MCP 用戶端 | 桌面版（`pc-cleanup.exe`） |
| **命令列**（`pc-cleanup.exe --cli`）或直接呼叫 PowerShell 腳本 | 不支援 MCP、但能執行指令的 agent | 桌面版，或這個 repo |

不論哪一種方式，**會改動電腦的動作都會在這台電腦跳出 Windows 確認視窗**。agent 只能提出要求，要由人按下「確定」才會執行。見[安全說明](#安全說明)。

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

`--` 之後的內容會原封不動交給 server，所以 `--mcp` 會傳給 `pc-cleanup.exe`。`--scope` 可以是 `local`（預設，只有目前專案）、`project`（寫進專案的 `.mcp.json`）或 `user`（所有專案）。用 `claude mcp list` 確認。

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

來源：<https://developers.openai.com/codex/mcp>（會轉址到目前的 Codex MCP 說明頁）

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

來源：<https://cursor.com/docs/context/mcp>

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

- 支援協定版本 2025-11-25、2025-06-18、2025-03-26、2024-11-05（initialize 交握）。要求不支援的版本時回應最新版本。`initialize` 之前除了 `ping` 以外的要求都會被拒絕。新式用戶端送 `server/discover` 探測時會收到 `-32601`，依規格它會改用 `initialize`。
- 工具清單和桌面版共用，新增的工具會自動出現。會改動電腦的工具（有 `apply` 參數）標有 `destructiveHint: true`。
- 工具在背景執行；執行期間仍會回應 `ping` 與處理 `notifications/cancelled`。被取消的呼叫不會收到回應，但已經開始的 PowerShell 步驟會執行完畢。
- 呼叫帶有 `_meta.progressToken` 時，工具執行期間每 10 秒送一次 `notifications/progress`。**逾時請設長一點**：`scan_large_items`、`scan_installed_apps` 可能要數分鐘，`health_check` 約 30 秒到數分鐘。
- stdout 只會輸出以換行分隔的 JSON-RPC 訊息。

## 不支援 MCP 的 agent

### `pc-cleanup.exe --cli`

命令列模式和 MCP 用同一套工具，輸出一個 JSON 物件到 stdout，不會開啟程式視窗。

```powershell
# 列出工具與參數 schema；"mutating": true 代表會改動電腦
pc-cleanup.exe --cli list-tools --lang zh-TW

# 唯讀工具直接執行
pc-cleanup.exe --cli scan_overview --arg top=5

# 用 JSON 傳參數：從 stdin（所有 shell 都適用）、從檔案，或直接寫在指令裡
'{"minSizeMB":500}' | pc-cleanup.exe --cli scan_large_items --json -
pc-cleanup.exe --cli scan_large_items --json-file args.json
pc-cleanup.exe --cli scan_large_items --json '{"minSizeMB":500}'   # PowerShell 7.3 以上、cmd、Bash
```

- `--arg 鍵=值` 設定一個參數；值能解析成 JSON 就用 JSON（`true`、`5`、`["D:\\"]`），否則當成字串（方便傳 Windows 路徑）。`--arg` 會覆蓋 `--json` 裡同名的參數。
- Windows PowerShell 5.1 啟動程式時會吃掉 `--json '...'` 裡的雙引號，請改用管線加 `--json -`、`--json-file` 或 `--arg`。
- 每次執行都是獨立的程序。需要工作階段的工具（除了 `start_session`、`measure_free`、`organize_undo` 以外都需要）會建立新的工作階段，除非加上 `--session <sessionDir>`（前一次結果中的路徑）或 `--session latest`。例如 `clear_folder` 只接受**同一個工作階段**中 `scan_cleanup_targets` 列出的資料夾。
- 輸出：`{"ok", "tool", "cancelled", "exitCode", "output", "data", "sessionDir"}`；參數錯誤時是 `{"ok": false, "error", "usage"}`。
- 結束代碼：`0` 成功、`1` 工具執行失敗、`2` 參數錯誤、`3` 使用者在確認視窗按了取消。
- 會改動電腦的工具一樣會跳確認視窗，沒有任何旗標可以略過；指令會等到有人回應才結束。

release 版是 Windows 視窗程式。agent 以導向輸出的方式執行（一般情況）時沒有問題；在互動式終端機直接輸入時，shell 可能不會等它結束，請把輸出接到管線，例如 PowerShell 用 `pc-cleanup.exe --cli list-tools | Out-String`，cmd 用 `... | more`。

### 直接呼叫 PowerShell 腳本

能執行 PowerShell 的 agent 也可以依照 [SKILL.zh-TW.md](../skills/windows-pc-cleanup/SKILL.zh-TW.md)，直接呼叫 `skills/windows-pc-cleanup/scripts/` 裡的腳本。會改動檔案的腳本要加 `-Apply` 才會執行，否則只試跑。**這條路沒有確認視窗**，「每次改動前先詢問」只靠 agent 遵守 SKILL.md。需要確認視窗時請用 `--cli` 或 MCP。

## 安全說明

- **確認視窗**：MCP、CLI 與桌面版中每個 `apply: true` 的呼叫，都會跳出 Windows 確認視窗，列出實際的資料夾或計畫；預設按鈕是「取消」。視窗會註明要求來自 MCP 用戶端或命令列。agent 無法代替你按下。
- **範圍檢查**由程式強制，不依賴 agent：`clear_folder`／`clean_old_files` 只接受 `scan_cleanup_targets` 列出的資料夾；整理計畫與紀錄必須在工作階段資料夾內。
- **MCP 與 CLI 模式不會遮蔽。** 桌面版的 AI 聊天在送到雲端模型前，可以遮蔽使用者名稱、路徑、電腦名稱與電子郵件地址；這只在內建聊天中生效。**MCP 與 CLI 模式下，工具結果（本機路徑、檔名、程式清單）會原樣交給 MCP 用戶端或呼叫的程式**，再由它送給它使用的模型。請選擇你信任、可以處理這些資料的 agent 與模型。
- 報告與紀錄含有本機路徑與檔名，分享前請先檢查。
