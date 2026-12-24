[English](../health-check-guide.md) | 繁體中文

# 健康檢查解讀指南

| 項目 | 怎麼看 | 門檻 | 常見誤判 |
|---|---|---|---|
| CPU | `health.json` 的 `cpu.totalPercent` 與 `topProcesses`（依程式名稱合併、除以邏輯處理器數） | 持續 ≥ 70% 列為注意 | 檢查本身（WMI、工作管理員、PowerShell）會占用 10–20%；`Win32_Processor.LoadPercentage` 是瞬間值，波動很大 |
| 核心態時間 | `privilegedPercent` | 長期 > 40% 可能是驅動或防毒掃描 | 大量程序啟動、WMI 查詢期間也會偏高 |
| 記憶體 | `usedPercent`、`commitPercent` | 使用率 ≥ 85% 注意；已認可 ≥ 90% 嚴重 | 「可用」很少不一定有問題，Windows 會拿空閒記憶體當快取；已認可接近上限才會真的卡 |
| 重複程序 | `duplicateProcesses`：同一個命令列 ≥ 4 個 | — | Flask / Django 的自動重載會讓一組伺服器有 2 個程序；瀏覽器、Electron 本來就多程序（不列入） |
| 磁碟 | `Get-PhysicalDisk` 的 HealthStatus、可靠性計數器 | 非 Healthy 為嚴重 | 一般權限下可靠性計數器（溫度、磨損）常是空的，不代表異常 |
| 剩餘空間 | `Get-PccDriveSnapshot` | 系統磁碟：< 15% 注意、< 5% 嚴重；其他磁碟：< 10% 注意 | 更新或大型下載期間會暫時變少，下結論前過一陣子再量一次 |
| 電源計畫／電源模式 | `performanceSettings` 的 `power-plan`：`powercfg /getactivescheme` 與 Windows 11 電源模式（`ActiveOverlayAcPowerScheme`） | 插電時是「最佳電源效率」或「省電」計畫列為資訊 | 廠商自訂計畫（例如以品牌命名）是正常的。效能只看插電時的電源模式。Windows 10 的 GUID `3af9b8d9-...` 視為平衡（推論：微軟只列出 Windows 11 的三種模式） |
| 儲存空間感知 | `storage-sense`：`HKCU\...\StorageSense\Parameters\StoragePolicy` 的 `01` 值，以及 `AllowStorageSenseGlobal` 群組原則 | 未開啟列為資訊 | `01` 這個值沒有微軟官方文件（社群資料一致）；結果看起來不對時，請使用者到「設定 > 系統 > 儲存空間」確認 |
| 非微軟的自動啟動服務 | `third-party-services`：`Win32_Service` 中 StartMode 為 Auto、程式檔案的 CompanyName 不是 Microsoft | ≥ 15 個列為資訊 | 防毒、顯示卡、音效、觸控板、VPN 的服務是正常而且常常必要的。在 `svchost.exe` 中執行的服務視為 Windows 服務。不要替使用者停止或停用 |
| SSD TRIM | `ssd-trim`：`fsutil behavior query DisableDeleteNotify` | 有 SSD 且 `NTFS DisableDeleteNotify = 1` 列為注意 | 0 代表 TRIM 開啟（正常）。部分系統沒有管理員權限時指令會失敗，標為「無法讀取」，不是異常 |
| 磁碟最佳化排程 | `optimize-schedule`：排程工作 `\Microsoft\Windows\Defrag\ScheduledDefrag` | 停用列為資訊 | SSD 上 Windows 會送 TRIM 而不是重組，維持開啟才是對的 |
| 背景應用程式 | `background-apps`：`BackgroundAccessApplications`、`LetAppsRunInBackground` 群組原則 | 不列為發現，只給建議 | 只影響 Microsoft Store 應用程式；一般桌面程式的背景執行要看開機啟動項目或服務 |
| 電池 | `powercfg /batteryreport /xml`：滿充容量 ÷ 設計容量 | < 60% 注意；< 40% 嚴重 | 循環次數 0 通常是韌體沒有回報 |
| 非預期關機 | 事件 41（Kernel-Power） | ≥ 3 次／30 天為注意 | 事件 6008 會和 41 成對出現，只算 41；使用者強制關機也會產生 |
| 藍色畫面 | 事件 1001（WER-SystemErrorReporting） | 有就列注意 | — |
| Windows Update | 事件來源 WindowsUpdateClient 的錯誤碼 | 依錯誤碼 | `0x80073D02` 只是 App 使用中無法更新，關掉就好 |
| 裝置 | `Get-PnpDevice` 狀態 Error / Degraded | 列為資訊 | VPN 的虛擬網卡（PANGP、TAP、Wintun）未連線時本來就是錯誤狀態 |
| 防毒 | `Get-MpComputerStatus` | 即時保護關閉為嚴重；病毒碼 > 7 天為注意 | 安裝其他防毒時 Defender 會自動停用 |
| 網卡驅動 | 事件來源 Netwtw*、rt640x64 等 | 列為資訊 | 偶發的「回傳無效值」影響不大，頻繁斷線才需要處理 |

## 用 computer use 看工作管理員

- 開啟方式：`request_access` 申請「工作管理員」，再 `open_application`。
- 系統管理員帳號下，工作管理員以提高的權限執行，computer use 的點擊與按鍵會被 Windows UIPI 擋下，只能截圖預設的「處理程序」分頁。看到點擊沒反應時，不要重試，也不要找其他方式繞過，直接改用效能計數器。
- 截圖可以用來確認整體 CPU、記憶體百分比與排序，和 `health-check.ps1` 的數據互相印證。
- 資源監視器（resmon）通常也需要提高權限。

## 回報方式

- 依嚴重度排序，每一項都說明「看到什麼、可能原因、建議做法、需不需要使用者動手」。
- 涉及結束程序、更新驅動、換硬體的建議，只建議、不執行。

## 記憶體分析（`scan-memory.ps1`）

| 項目 | 怎麼看 | 門檻 | 常見誤判 |
|---|---|---|---|
| 已認可（commit） | `memory.json` 的 `system.commitPercent`（來自 `GetPerformanceInfo`） | ≥ 80% 注意、≥ 90% 嚴重 | 已認可是程式「預訂」的記憶體，不是實體記憶體用量；分頁檔還有餘裕時，數字高還不算有問題 |
| 可用記憶體 | `system.ramAvailableBytes`、`standbyBytes` | 只有在已認可低於 80% 時列為資訊 | Windows 會把空閒記憶體當 Standby 快取，需要時立刻還回來；只是「可用」少不代表有問題 |
| 各應用程式用量 | `apps`（子程序歸到最上層的非 shell 程序，往上遇到 explorer、services 等系統程序就停）、`appInstances`、`byName` | Private Bytes ≥ max(2 GB, 實體記憶體 8%) 的應用程式列出結論（最多 5 個） | 瀏覽器與 Electron 程式（Claude Desktop、VS Code、Slack）本來就是多程序，要看總量不是程序數。`Service` 代表 Session 0 的 Windows 服務（例如 `vmcompute.exe` 服務 WSL／Docker／沙箱、`MsMpEng.exe` 是防毒）：不要結束它們，要找出背後是哪個功能 |
| Private Bytes 與 Working Set | `PrivateBytes`、`WorkingSetBytes` | — | Private Bytes 是只有該程序能用、計入已認可的記憶體；Working Set 是目前在實體記憶體裡的部分，含共用 DLL 頁面，所以加總會重複計算；記憶體被換出或壓縮時 Working Set 可能比 Private Bytes 小。找元兇要依 Private Bytes 排序 |
| 殘留程序 | `orphans`：父程序已結束的 bash、conhost、node、python、cargo 等，附啟動時間與依命令列推測的 `LikelyTool` | ≥ 10 個或 ≥ 1 GB 列為注意 | 有些是刻意脫離父程序在背景執行的（背景伺服器、`Start-Process`）。`LikelyTool` 是從命令列與路徑文字推測的 |
| 持續成長 | `growing`：三次取樣 Private Bytes（≥ 32 MB）或 Handle（≥ 300）都在增加 | ≥ 200 MB/分 或 ≥ 2000 個 Handle/分 列為注意 | 載入、編譯、建索引、虛擬機填快取都會成長一陣子；下結論前用較長的 `-SampleSeconds` 再跑一次 |
| 核心集區 | `pagedPoolBytes`、`nonPagedPoolBytes` | 非分頁 ≥ max(1 GB, 實體 4%) 資訊、≥ max(3 GB, 10%) 注意；分頁 ≥ max(3 GB, 10%) 資訊、≥ max(6 GB, 20%) 注意（推論：經驗門檻，不是微軟公布的數字） | Hyper-V／WSL、VPN、大量網路流量都會讓集區變大；重新開機後仍持續成長才比較像驅動程式洩漏 |
| WSL | `wsl.wslVmBytes`（`vmmemWSL`）、`wsl.wslconfig.memory` | ≥ max(2 GB, 實體 10%) 列出結論 | 沒有設定 `memory=` 時 WSL 2 最多可用實體記憶體的 50%（[Microsoft Learn](https://learn.microsoft.com/en-us/windows/wsl/wsl-config)）。`wsl --shutdown` 會關閉所有發行版與虛擬機，Docker 容器與裡面正在跑的程式都會結束 |
| 分頁檔 | `pageFiles`（配置、使用中、尖峰、是否系統管理、所在磁碟剩餘空間） | 沒有分頁檔，或已認可 ≥ 80% 時系統管理的分頁檔所在磁碟剩不到 10 GB，列為注意 | 分頁檔在別的磁碟沒有問題：已認可上限＝實體記憶體＋所有分頁檔，與位置無關。要注意的是那顆磁碟的空間（滿了系統管理的分頁檔就長不大）、速度，以及不能是可移除的磁碟 |
| 未歸屬的已認可量 | `unattributedCommitBytes`＝已認可 − 所有程序 Private Bytes 合計 | ≥ max(8 GB, 已認可 25%) 列為資訊 | 差額來自核心集區、以分頁檔為後盾的共用記憶體區段（瀏覽器、GPU 驅動、虛擬機）以及讀不到數字的受保護程序 |

- 所有建議都只是建議。結束任何程序前，先確認是誰的、是否有人在用（AI agent session、建置／測試工具如 cargo、python、node、開發伺服器、編輯器）。預估可釋放量是估計值（等於要關閉的程式的 Private Bytes，不含 Windows 服務）。
- Standby／Modified 來自 `Win32_PerfRawData_PerfOS_Memory`，第一次查詢可能要數十秒；超過 `-CounterTimeoutSeconds`（預設 20 秒）會標示無法取得，不會讓腳本失敗。
