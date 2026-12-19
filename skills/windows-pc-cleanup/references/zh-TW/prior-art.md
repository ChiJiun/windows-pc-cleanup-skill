[English](../prior-art.md) | 繁體中文

# 參考過的開源專案

設計本 skill 前查過的專案。這裡只記錄設計上的啟發，沒有複製它們的程式碼。

| 專案 | 類型 | 借鏡的地方 |
|---|---|---|
| [BleachBit](https://www.bleachbit.org/) | 跨平台清理工具（GPL） | 以「清理器」為單位列出位置、提供預覽 |
| [WinDirStat](https://github.com/windirstat/windirstat) | 磁碟用量視覺化（GPL-2.0） | 先找出大檔案與大資料夾，再由使用者決定 |
| [FluentCleaner](https://github.com/builtbybel/FluentCleaner) | Windows 清理工具，使用 winapp2.ini 規則 | 清理位置用資料定義，而不是寫死在程式裡 |
| [sifty](https://vortrix5.github.io/sifty/) | 終端機清理工具 | 只刪到資源回收筒，讓每次清理都能還原 |
| macOS cleaner skills（例如 daymade、fernandezbaptiste 的 `macos-cleaner`） | Claude Code skill | 互動式分析、刪除前先徵求確認的流程 |
| [kondo](https://github.com/tbillington/kondo) | 專案產物清理工具（MIT） | 用資料夾名稱加上同層的專案檔辨識產物（`node_modules`＋`package.json`、`target`＋`Cargo.toml`…） |
| [npkill](https://github.com/voidcosmos/npkill) | 找 `node_modules` 的工具（MIT） | 標出已安裝程式需要的 `node_modules`，不列為可刪；本 skill 則只列出 git 專案裡被 gitignore 排除的資料夾 |

「已知程式」附註參考的官方說明：[Playwright：管理瀏覽器](https://playwright.dev/docs/browsers)、[JetBrains：IDE 使用的資料夾](https://www.jetbrains.com/help/idea/directories-used-by-the-ide-to-store-settings-caches-plugins-and-logs.html)、[Ollama CLI](https://docs.ollama.com/cli)、[Microsoft：Compact OS](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/compact-os)。

本 skill 的不同之處：

- 專注 Windows，處理 junction、硬連結、UIPI、PowerShell 5.1 編碼等 Windows 特有陷阱。
- 清理、檔案整理、軟硬體健康檢查放在同一個流程，最後產生可溯源的 HTML 報告。
- 用通則（快取資料夾名稱、只差版本號的資料夾、gitignore 加專案檔）找可清的空間，而不是替每個程式維護一份清單。
- 判斷 git 專案能不能移除前，比對本機的遠端追蹤分支（不 fetch、不使用網路協定；預設只找常見的開發資料夾，不找下載、桌面、OneDrive、暫存、AppData；只有專案寫的每個路徑都證明在本機固定磁碟上（白名單）才執行 git，其他跳過；列出紀錄的時間，無法確認的一律保留）；不執行專案自己 git 設定裡的指令；腳本絕不刪除整個專案。
- 所有會改動電腦的腳本預設試跑，每個動作都寫入 `actions.jsonl`，並附還原方式。
