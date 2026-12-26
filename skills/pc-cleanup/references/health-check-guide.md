English | [繁體中文](zh-TW/health-check-guide.md)

# Health Check Interpretation Guide

| Item | What to look at | Threshold | Common false alarms |
|---|---|---|---|
| CPU | `cpu.totalPercent` and `topProcesses` in `health.json` (grouped by program name, divided by the number of logical processors) | Sustained ≥ 70% is a warning | The check itself (WMI, Task Manager, PowerShell) uses 10–20%; `Win32_Processor.LoadPercentage` is an instantaneous value and fluctuates a lot |
| Kernel time | `privilegedPercent` | Consistently > 40% may point to a driver or antivirus scanning | Also high while many processes are starting or during WMI queries |
| Memory | `usedPercent`, `commitPercent` | Usage ≥ 85% is a warning; commit ≥ 90% is critical | Little "available" memory is not necessarily a problem, since Windows uses free memory as cache; things only really slow down when commit nears its limit |
| Duplicate processes | `duplicateProcesses`: the same command line ≥ 4 times | — | Flask / Django auto-reload gives each server 2 processes; browsers and Electron apps are multi-process by design (not counted) |
| Disk | `Get-PhysicalDisk` HealthStatus, reliability counters | Anything other than Healthy is critical | Without admin rights the reliability counters (temperature, wear) are often empty; that is not a fault |
| Free space | `Get-PccDriveSnapshot` | System drive: < 15% warning, < 5% critical. Other drives: < 10% warning | Free space drops temporarily during updates and big downloads; re-measure later before concluding |
| Power plan / power mode | `performanceSettings` id `power-plan`: `powercfg /getactivescheme` and the Windows 11 power mode (`ActiveOverlayAcPowerScheme`) | "Best power efficiency" or the Power saver plan while plugged in is listed as info | OEM plans (for example a vendor-named plan) are normal. The power mode only matters while plugged in for desktop performance. GUID `3af9b8d9-...` from Windows 10 is treated as balanced (inference: Microsoft only lists three Windows 11 modes) |
| Storage Sense | id `storage-sense`: `HKCU\...\StorageSense\Parameters\StoragePolicy` value `01`, and the `AllowStorageSenseGlobal` policy | Off is listed as info | The `01` value is not documented by Microsoft (community sources agree); if it looks wrong, check Settings > System > Storage |
| Non-Microsoft auto-start services | id `third-party-services`: `Win32_Service` with StartMode Auto whose program file's CompanyName is not Microsoft | ≥ 15 is listed as info | Antivirus, GPU, audio, touchpad and VPN services are normal and often necessary. Services hosted in `svchost.exe` are treated as Windows services. Never stop or disable them for the user |
| SSD TRIM | id `ssd-trim`: `fsutil behavior query DisableDeleteNotify` | `NTFS DisableDeleteNotify = 1` with an SSD is a warning | 0 means TRIM is on (normal). The command can fail on some systems without admin; that is reported as unknown, not a fault |
| Drive optimization schedule | id `optimize-schedule`: scheduled task `\Microsoft\Windows\Defrag\ScheduledDefrag` | Disabled is listed as info | On SSDs Windows sends TRIM instead of defragmenting, so leaving it on is correct |
| Background apps | id `background-apps`: `BackgroundAccessApplications`, the `LetAppsRunInBackground` policy | Never a finding; advice only | Only affects Microsoft Store apps. Desktop programs that run in the background are startup items or services instead |
| Battery | `powercfg /batteryreport /xml`: full charge capacity ÷ design capacity | < 60% warning; < 40% critical | A cycle count of 0 usually means the firmware does not report it |
| Unexpected shutdowns | Event 41 (Kernel-Power) | ≥ 3 in 30 days is a warning | Event 6008 appears in pairs with 41, so count only 41; forced shutdowns by the user also produce it |
| Blue screens | Event 1001 (WER-SystemErrorReporting) | Any occurrence is a warning | — |
| Windows Update | Error codes from the WindowsUpdateClient event source | Depends on the code | `0x80073D02` just means an app was in use and could not be updated; closing it fixes it |
| Devices | `Get-PnpDevice` with status Error / Degraded | Info | VPN virtual adapters (PANGP, TAP, Wintun) are normally in an error state while disconnected |
| Antivirus | `Get-MpComputerStatus` | Real-time protection off is critical; signatures > 7 days old is a warning | Defender disables itself automatically when another antivirus is installed |
| Network adapter driver | Event sources Netwtw*, rt640x64, etc. | Info | An occasional "returned an invalid value" has little impact; only frequent disconnects need attention |

## Looking at Task Manager with computer use

- To open it: request access to Task Manager with `request_access`, then call `open_application`.
- On an administrator account, Task Manager runs elevated, and Windows UIPI blocks computer use clicks and key presses, so you can only screenshot the default Processes tab. If clicks have no effect, do not retry and do not look for another way around it; switch to the performance counters.
- Screenshots are useful to confirm overall CPU and memory percentages and the sort order, and to cross-check the `health-check.ps1` data.
- Resource Monitor (resmon) usually needs elevation as well.

## How to report

- Sort by severity. For each item, explain what was seen, the likely cause, the recommended fix, and whether the user needs to do anything.
- Recommendations that involve ending processes, updating drivers, or replacing hardware are recommendations only; do not carry them out.

## Memory analysis (`scan-memory.ps1`)

| Item | What to look at | Threshold | Common false alarms |
|---|---|---|---|
| Commit | `system.commitPercent` in `memory.json` (from `GetPerformanceInfo`) | ≥ 80% warning, ≥ 90% critical | Commit is reserved memory, not physical RAM in use; a high value with page file headroom left is not yet a problem |
| Available memory | `system.ramAvailableBytes`, `standbyBytes` | Listed as info only when commit is below 80% | Windows uses free RAM as Standby cache and hands it back instantly; little "available" memory alone does not mean anything is wrong |
| Per-application usage | `apps` (child processes grouped under the topmost non-shell process below system processes such as explorer or services), `appInstances`, `byName` | An app with Private Bytes ≥ max(2 GB, 8% of RAM) gets a finding (top 5) | Browsers and Electron apps (Claude Desktop, VS Code, Slack) are multi-process by design; look at the total, not the process count. `Service` marks session 0 Windows services (for example `vmcompute.exe` for WSL / Docker / Sandbox, `MsMpEng.exe` for antivirus): never end them, find the feature behind them instead |
| Private Bytes vs Working Set | `PrivateBytes`, `WorkingSetBytes` | — | Private Bytes is memory only that process can use and it counts toward commit; Working Set is what is in RAM right now and includes shared DLL pages, so Working Set totals double count, and Working Set can be smaller than Private Bytes when memory is paged out or compressed. Rank culprits by Private Bytes |
| Leftover processes | `orphans`: bash, conhost, node, python, cargo and similar whose parent has exited, with start time and a `LikelyTool` guessed from the command line | ≥ 10 or ≥ 1 GB is a warning | Some are detached on purpose (background servers, `Start-Process`). `LikelyTool` is a guess from text in the command line and path |
| Growing processes | `growing`: Private Bytes (≥ 32 MB) or handles (≥ 300) increased in all three samples | ≥ 200 MB/min or ≥ 2000 handles/min is a warning | Loading, compiling, indexing and a VM filling its cache all grow for a while; repeat with a longer `-SampleSeconds` before calling it a leak |
| Kernel pools | `pagedPoolBytes`, `nonPagedPoolBytes` | Non-paged ≥ max(1 GB, 4% of RAM) info, ≥ max(3 GB, 10%) warning; paged ≥ max(3 GB, 10%) info, ≥ max(6 GB, 20%) warning (inference: rule-of-thumb thresholds, not published by Microsoft) | Hyper-V / WSL, VPNs and heavy networking raise them; only steady growth after a restart points to a driver leak |
| WSL | `wsl.wslVmBytes` (`vmmemWSL`), `wsl.wslconfig.memory` | ≥ max(2 GB, 10% of RAM) gets a finding | Without `memory=`, WSL 2 may use up to 50% of RAM ([Microsoft Learn](https://learn.microsoft.com/en-us/windows/wsl/wsl-config)). `wsl --shutdown` stops every distribution and the VM, ending Docker containers and anything running inside |
| Page file | `pageFiles` (allocated, in use, peak, system managed, free space on its drive) | No page file, or a system-managed page file on a drive with < 10 GB free while commit ≥ 80%, is a warning | A page file on another drive is fine: the commit limit = RAM + all page files wherever they are. What matters is that drive's free space (a system-managed page file cannot grow on a full drive), its speed, and that it is not removable |
| Unattributed commit | `unattributedCommitBytes` = commit − sum of process Private Bytes | ≥ max(8 GB, 25% of commit) is info | Kernel pools, page-file-backed shared sections (browsers, GPU drivers, VMs) and protected processes that hide their numbers make up the difference |

- Every suggestion is advice only. Before ending anything, confirm whose it is and whether anyone is using it (AI agent sessions, build/test tools such as cargo, python and node, dev servers, editors). Freeable amounts are estimates (the Private Bytes of what would be closed, excluding Windows services).
- Standby / Modified come from the `Win32_PerfRawData_PerfOS_Memory` class, which can take tens of seconds the first time; after `-CounterTimeoutSeconds` (default 20) they are marked unavailable instead of failing.
