# 唯讀：軟硬體健康檢查。產生 health.json，內含 findings（嚴重度 + 說明 + 建議）。
# 不會結束任何程序、不會改任何設定。
param([Parameter(Mandatory)][string]$SessionDir, [int]$CpuSamples = 3, [int]$EventDays = 7, [ValidateSet('zh-TW', 'en')][string]$Lang)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$findings = New-Object System.Collections.Generic.List[object]
function Add-Finding($Severity, $Area, $Title, $Detail, $Advice) {
    $findings.Add([pscustomobject]@{ Severity = $Severity; Area = $Area; Title = $Title; Detail = $Detail; Advice = $Advice })
}
$sep = Msg '、' ', '

$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$uptimeH = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1)

# ---- CPU：用效能計數器拆解到程式層級 ----
$n = [Environment]::ProcessorCount
$cpu = $null
try {
    # 取樣期間有程序結束時，Get-Counter 會回報「樣本無效」；略過這些樣本，不要整個中止
    $c = Get-Counter '\Process(*)\% Processor Time' -SampleInterval 2 -MaxSamples $CpuSamples -ErrorAction SilentlyContinue
    if (-not $c) { throw (Msg '效能計數器沒有回傳任何樣本（可能是計數器被停用或名稱被在地化）' 'Performance counters returned no samples (counters may be disabled or localized)') }
    $byProc = $c.CounterSamples | Where-Object { $_.Status -eq 0 -and $_.InstanceName -notin '_total', 'idle' } |
        Group-Object { $_.InstanceName -replace '#\d+$', '' } | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; CpuPercent = [math]::Round((($_.Group | Measure-Object CookedValue -Sum).Sum) / $CpuSamples / $n, 1); Instances = [int]($_.Group.Count / $CpuSamples) }
        } | Sort-Object CpuPercent -Descending
    $sys = @(Get-Counter '\Processor(_Total)\% Privileged Time', '\Processor(_Total)\% User Time', '\Processor(_Total)\% Interrupt Time' -SampleInterval 1 -MaxSamples 2 -ErrorAction SilentlyContinue)
    $last = if ($sys.Count) { $sys[-1].CounterSamples } else { @() }
    $cpu = [ordered]@{
        totalPercent = [math]::Round(($byProc | Measure-Object CpuPercent -Sum).Sum, 1)
        privilegedPercent = [math]::Round(($last | Where-Object Path -match 'privileged').CookedValue, 1)
        userPercent = [math]::Round(($last | Where-Object Path -match 'user time').CookedValue, 1)
        interruptPercent = [math]::Round(($last | Where-Object Path -match 'interrupt').CookedValue, 1)
        topProcesses = @($byProc | Select-Object -First 12)
    }
    if ($cpu.totalPercent -ge 70) {
        $top = ($cpu.topProcesses | Select-Object -First 4 | ForEach-Object { Msg "$($_.Name) $($_.CpuPercent)%（$($_.Instances) 個）" "$($_.Name) $($_.CpuPercent)% ($($_.Instances) instances)" }) -join $sep
        Add-Finding 'warn' 'CPU' (Msg "CPU 持續偏高（約 $($cpu.totalPercent)%）" "CPU usage is high (about $($cpu.totalPercent)%)") `
            (Msg "主要來源：$top。注意：檢查本身（WMI、工作管理員）也會占用一部分。" "Main sources: $top. Note: the check itself (WMI, Task Manager) also uses some CPU.") `
            (Msg '先看是否有重複啟動或殘留的程式（見「殘留的開發伺服器」），不要直接結束不確定用途的程序。' 'First look for duplicate or leftover programs (see the leftover dev server finding); do not kill processes whose purpose is unclear.')
    }
} catch { Add-Finding 'info' 'CPU' (Msg '無法讀取效能計數器' 'Cannot read performance counters') $_.Exception.Message (Msg '可改用工作管理員或資源監視器人工檢查。' 'Check manually with Task Manager or Resource Monitor.') }

# ---- 記憶體 ----
$areaMem = Msg '記憶體' 'Memory'
$memUsedPct = [math]::Round((1 - ($os.FreePhysicalMemory * 1KB) / $cs.TotalPhysicalMemory) * 100, 1)
$commitPct = [math]::Round((($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / $os.TotalVirtualMemorySize) * 100, 1)
# 記憶體元兇分析：30 分鐘內、同語言跑過 scan-memory 就沿用 memory.json；否則用不取樣的快速模式（幾秒，不做洩漏偵測）補跑一次
$memFindings = @()
try {
    $memJson = Join-Path $SessionDir 'memory.json'
    $mem = Read-PccJson $memJson
    $fresh = $mem -and $mem.collectedAt -and ([datetime]$mem.collectedAt) -gt (Get-Date).AddMinutes(-30) -and $mem.lang -eq $script:PccLang
    if (-not $fresh) {
        & "$PSScriptRoot\scan-memory.ps1" -SessionDir $SessionDir -SampleSeconds 0 -CounterTimeoutSeconds 5 -Lang $script:PccLang | Out-Null
        $mem = Read-PccJson $memJson
        # 剛補跑的 scan-memory 用 GetPerformanceInfo 算已認可比例，這裡用的是 Win32_OperatingSystem，兩個來源在 90% 邊界可能差零點幾；
        # 改用同一次量測的數字，避免同時列出 scan-memory 的 warn 與下面通用的 critical。沿用舊的 memory.json 時維持這裡自己量的（要反映現在的狀況）
        if ($mem -and $mem.PSObject.Properties['system'] -and $null -ne $mem.system.commitPercent) { $commitPct = [double]$mem.system.commitPercent }
    }
    if (-not $mem) { throw (Msg '沒有產生 memory.json' 'memory.json was not produced') }
    $memFindings = @($mem.findings | Where-Object { $_ -and $_.Title })
    foreach ($f in $memFindings) {
        $adv = (@($f.Advice, $f.UserAction, $f.Caution) | Where-Object { $_ }) -join ' '
        Add-Finding $f.Severity $areaMem $f.Title ((@($f.Who, $f.Why) | Where-Object { $_ }) -join (Msg '。' '. ')) $adv
    }
} catch { Add-Finding 'info' $areaMem (Msg '記憶體元兇分析失敗' 'Memory analysis failed') $_.Exception.Message (Msg '可以單獨執行 scan-memory.ps1 查看。' 'Run scan-memory.ps1 on its own to check.') }
# 元兇分析有「已認可」結論時，它已涵蓋下面兩條通用判斷；有「可用記憶體少」結論時，它已說明實體記憶體使用率高的情況。
# 其餘情況（例如沿用的舊 memory.json 沒有 commit 結論，但現在 commit 已經很高）照原本的判斷列出。
# 沿用的舊檔若只有 warn 等級的 commit 結論、但現在已 ≥ 90%，仍列出通用的 critical
$memHasCommit = [bool]($memFindings | Where-Object { $_.Kind -eq 'commit' -and ($commitPct -lt 90 -or $_.Severity -eq 'critical') })
$memHasAvail = [bool]($memFindings | Where-Object Kind -eq 'available')
if ($memHasCommit) { }
elseif ($commitPct -ge 90) { Add-Finding 'critical' $areaMem (Msg "已認可記憶體 $commitPct%，接近上限" "Committed memory at $commitPct%, near the limit") (Msg "實體記憶體使用 $memUsedPct%。" "Physical memory in use: $memUsedPct%.") (Msg '關閉不用的瀏覽器分頁與程式，必要時重新開機。' 'Close unused browser tabs and apps; restart if needed.') }
elseif ($memUsedPct -ge 85 -and -not $memHasAvail) { Add-Finding 'warn' $areaMem (Msg "記憶體使用率 $memUsedPct%" "Memory usage $memUsedPct%") (Msg "已認可 $commitPct%。" "Committed: $commitPct%.") (Msg '關閉不用的瀏覽器分頁與程式；Chrome 可開啟「記憶體節省」。' 'Close unused browser tabs and apps; consider Chrome Memory Saver.') }

# ---- 殘留的開發伺服器／重複程序 ----
$all = @(Get-CimInstance Win32_Process)
$devNames = 'python.exe', 'pythonw.exe', 'node.exe', 'java.exe', 'dotnet.exe', 'ruby.exe', 'php.exe', 'deno.exe', 'bun.exe'
$dup = @($all | Where-Object { $devNames -contains $_.Name -and $_.CommandLine } | Group-Object CommandLine | Where-Object Count -ge 4 | ForEach-Object {
    $g = $_.Group
    [pscustomobject]@{
        CommandLine = $(if ($_.Name.Length -gt 200) { $_.Name.Substring(0, 200) + '…' } else { $_.Name })
        Count = $_.Count
        FirstStart = ($g | Sort-Object CreationDate | Select-Object -First 1).CreationDate.ToString('yyyy-MM-dd HH:mm')
        WorkingSetBytes = [int64](($g | Measure-Object WorkingSetSize -Sum).Sum)
        Pids = @($g | ForEach-Object { $_.ProcessId })
    }
})
foreach ($d in $dup) {
    $exe = [System.IO.Path]::GetFileName((($d.CommandLine -replace '^"', '') -split '"| ')[0])
    Add-Finding 'warn' (Msg '程序' 'Processes') (Msg "同一個指令有 $($d.Count) 個 $exe 程序在跑" "$($d.Count) $exe processes running the same command") `
        (Msg "$($d.CommandLine)（最早 $($d.FirstStart) 啟動，共 $(Format-PccSize $d.WorkingSetBytes)）" "$($d.CommandLine) (first started $($d.FirstStart), $(Format-PccSize $d.WorkingSetBytes) total)") `
        (Msg '很可能是重複啟動後沒關的開發伺服器。先確認沒有人在用，再由使用者決定要不要結束。' 'Likely a dev server started repeatedly and never stopped. Confirm nobody is using it, then let the user decide whether to stop it.')
}
$oldConsoles = @($all | Where-Object { $_.Name -eq 'conhost.exe' -and $_.CreationDate -lt (Get-Date).AddDays(-1) }).Count

# ---- 磁碟 ----
$areaDisk = Msg '磁碟' 'Disk'
$disks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue | ForEach-Object {
    $r = $_ | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
    [pscustomobject]@{ Name = $_.FriendlyName; Health = "$($_.HealthStatus)"; Status = "$($_.OperationalStatus)"; Temperature = $r.Temperature; Wear = $r.Wear; ReadErrorsUncorrected = $r.ReadErrorsUncorrected; PowerOnHours = $r.PowerOnHours }
})
foreach ($d in $disks) { if ($d.Health -ne 'Healthy') { Add-Finding 'critical' $areaDisk (Msg "$($d.Name) 健康狀態：$($d.Health)" "$($d.Name) health: $($d.Health)") (Msg "運作狀態 $($d.Status)" "Operational status $($d.Status)") (Msg '立即備份重要資料，並檢查或更換硬碟。' 'Back up important data now and check or replace the disk.') } }
foreach ($v in Get-PccDriveSnapshot) {
    if (-not $v.SizeBytes) { continue }
    $pct = [math]::Round($v.FreeBytes / $v.SizeBytes * 100, 1)
    $space = "$(Format-PccSize $v.FreeBytes) / $(Format-PccSize $v.SizeBytes)"
    if ($v.Drive -eq $env:SystemDrive) {
        # 系統磁碟的門檻比較高：Windows 更新、分頁檔、休眠檔與程式暫存都需要空間，太滿會讓更新失敗、系統變慢
        $sysAdvice = Msg '先看 scan-cleanup-targets（快取）、scan-system-items（Windows.old、休眠檔、系統還原等 C 類項目）與 scan-large-items 的系統磁碟資料夾大小，再決定要清哪些；也可以開啟「儲存空間感知」。' 'Check scan-cleanup-targets (caches), scan-system-items (Windows.old, hibernation file, restore points and other category C items) and the system drive folder sizes from scan-large-items before deciding what to clean; turning on Storage Sense also helps.'
        if ($pct -lt 5) { Add-Finding 'critical' $areaDisk (Msg "系統磁碟 $($v.Drive) 可用空間只剩 $pct%" "System drive $($v.Drive) has only $pct% free") ($space + (Msg '。空間太少會讓 Windows 更新失敗、程式無法寫入暫存而當掉。' '. This little space can make Windows Update fail and programs crash when they cannot write temp files.')) $sysAdvice }
        elseif ($pct -lt 15) { Add-Finding 'warn' $areaDisk (Msg "系統磁碟 $($v.Drive) 可用空間只剩 $pct%" "System drive $($v.Drive) has only $pct% free") ($space + (Msg '。建議系統磁碟至少保留 15% 可用空間。' '. Keeping at least 15% free on the system drive is recommended.')) $sysAdvice }
    } elseif ($pct -lt 10) { Add-Finding 'warn' $areaDisk (Msg "$($v.Drive) 可用空間只剩 $pct%" "$($v.Drive) has only $pct% free") $space (Msg '依清理建議釋放空間。' 'Free up space following the cleanup suggestions.') }
}

# ---- 效能相關設定（只讀取，不修改；每一項都附白話建議） ----
$areaPerf = Msg '效能設定' 'Performance settings'
$settings = New-Object System.Collections.Generic.List[object]
function Add-Setting($Id, $Name, $Value, $Status, $Advice, $Data = $null) {
    # Status：ok = 不需處理；notice = 建議看一下；unknown = 無法讀取
    $settings.Add([pscustomobject]@{ Id = $Id; Name = $Name; Value = $Value; Status = $Status; Advice = $Advice; Data = $Data })
}
# 電源計畫與電源模式（Windows 11 的電源模式就是以前的 overlay）
$schemeOut = (powercfg /getactivescheme 2>$null) -join ' '
$schemeGuid = if ($schemeOut -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') { $Matches[1].ToLowerInvariant() } else { $null }
$schemeName = if ($schemeOut -match '\(([^)]+)\)\s*$') { $Matches[1] } else { '' }
$pwr = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue
$modeName = @{
    '961cc777-2547-4f9d-8174-7d86181b8a7a' = (Msg '最佳電源效率' 'Best power efficiency'); 'ded574b5-45a0-4f42-8737-46345c09c238' = (Msg '最佳效能' 'Best performance')
    '00000000-0000-0000-0000-000000000000' = (Msg '平衡' 'Balanced'); '3af9b8d9-7c97-431d-ad78-34a8bfea439f' = (Msg '平衡' 'Balanced')
}
$acMode = if ($pwr -and $pwr.ActiveOverlayAcPowerScheme) { "$($pwr.ActiveOverlayAcPowerScheme)".ToLowerInvariant() } else { $null }
$acModeName = if ($acMode -and $modeName.ContainsKey($acMode)) { $modeName[$acMode] } elseif ($acMode) { $acMode } else { '' }
$powerValue = (Msg "電源計畫：$schemeName" "Power plan: $schemeName") + $(if ($acModeName) { Msg "；插電時的電源模式：$acModeName" "; power mode when plugged in: $acModeName" } else { '' })
$powerAdvice = Msg '在「設定 > 系統 > 電源與電池 > 電源模式」調整。插電時用「平衡」或「最佳效能」；「最佳電源效率」或「省電」計畫會降低 CPU 速度，電腦會覺得慢。' 'Change it in Settings > System > Power & battery > Power mode. Use Balanced or Best performance when plugged in; Best power efficiency or the Power saver plan slows the CPU and makes the PC feel sluggish.'
if (-not $schemeGuid) { Add-Setting 'power-plan' (Msg '電源計畫' 'Power plan') (Msg '無法讀取' 'unreadable') 'unknown' $powerAdvice }
elseif ($schemeGuid -eq 'a1841308-3541-4fab-bc81-f71556f20b4a' -or $acMode -eq '961cc777-2547-4f9d-8174-7d86181b8a7a') {
    Add-Setting 'power-plan' (Msg '電源計畫' 'Power plan') $powerValue 'notice' $powerAdvice ([ordered]@{ scheme = $schemeGuid; acPowerMode = $acMode })
    Add-Finding 'info' $areaPerf (Msg '插電時使用省電的電源設定' 'A power-saving setting is used while plugged in') $powerValue $powerAdvice
} else { Add-Setting 'power-plan' (Msg '電源計畫' 'Power plan') $powerValue 'ok' $powerAdvice ([ordered]@{ scheme = $schemeGuid; acPowerMode = $acMode }) }

# 儲存空間感知（使用者設定 StoragePolicy\01；群組原則可以封鎖）
$ssPolicy = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\StorageSense' -Name AllowStorageSenseGlobal -ErrorAction SilentlyContinue).AllowStorageSenseGlobal
$ssOn = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy' -Name '01' -ErrorAction SilentlyContinue).'01'
$ssAdvice = Msg '在「設定 > 系統 > 儲存空間 > 儲存空間感知」開啟，Windows 會在空間不足或定期時自動清暫存檔與舊的資源回收筒項目；可以自己設定要不要清「下載」資料夾（建議設為「永不」）。' 'Turn it on in Settings > System > Storage > Storage Sense. Windows then cleans temp files and old Recycle Bin items automatically when space is low or on a schedule; you choose whether it touches Downloads (setting it to "Never" is recommended).'
if ($ssPolicy -eq 0) { Add-Setting 'storage-sense' (Msg '儲存空間感知' 'Storage Sense') (Msg '被群組原則停用' 'disabled by Group Policy') 'notice' (Msg '公司或學校的管理員停用了這個功能，請洽管理員。' 'Your organization''s administrator turned this off; ask them.') }
elseif ($ssOn -eq 1) { Add-Setting 'storage-sense' (Msg '儲存空間感知' 'Storage Sense') (Msg '已開啟' 'on') 'ok' $ssAdvice }
else {
    Add-Setting 'storage-sense' (Msg '儲存空間感知' 'Storage Sense') (Msg '未開啟' 'off') 'notice' $ssAdvice
    Add-Finding 'info' $areaPerf (Msg '儲存空間感知沒有開啟' 'Storage Sense is off') '' $ssAdvice
}

# 非微軟、自動啟動的服務（以服務程式的檔案資訊判斷發行者；svchost 內的服務視為 Windows 服務）
$autoSvc = @(Get-CimInstance Win32_Service -Filter "StartMode='Auto'" -ErrorAction SilentlyContinue | ForEach-Object {
    $pn = "$($_.PathName)"
    $exe = if ($pn -match '^\s*"([^"]+)"') { $Matches[1] } elseif ($pn -match '^\s*(.+?\.exe)\b') { $Matches[1] } else { $pn.Trim() }
    $exe = [Environment]::ExpandEnvironmentVariables($exe)
    $company = try { (Get-Item -LiteralPath $exe -ErrorAction Stop).VersionInfo.CompanyName } catch { $null }
    if ($company -notmatch 'Microsoft') {
        [pscustomobject]@{ Name = $_.Name; DisplayName = $_.DisplayName; State = $_.State; Company = $(if ($company) { $company.Trim() } else { $null }); Path = $exe }
    }
} | Sort-Object Company, DisplayName)
$svcAdvice = Msg '這些是其他公司的程式（驅動程式工具、更新服務、防毒、遠端工具等）開機就啟動的服務。不要直接停用；先確認用途，不需要的軟體請整個解除安裝，或在該軟體的設定裡關閉。真的要改，請在 services.msc 把「啟動類型」改成「手動」並記下原設定。' 'These are services from other vendors (driver tools, updaters, antivirus, remote tools) that start with Windows. Do not just disable them; find out what each one is for, then uninstall software you do not need or turn the feature off in its settings. If you must change one, set its Startup type to Manual in services.msc and note the original setting.'
Add-Setting 'third-party-services' (Msg '非微軟的自動啟動服務' 'Non-Microsoft auto-start services') (Msg "$($autoSvc.Count) 個" "$($autoSvc.Count)") $(if ($autoSvc.Count -ge 15) { 'notice' } else { 'ok' }) $svcAdvice $autoSvc
if ($autoSvc.Count -ge 15) {
    Add-Finding 'info' $areaPerf (Msg "有 $($autoSvc.Count) 個非微軟的服務會開機自動啟動" "$($autoSvc.Count) non-Microsoft services start automatically") (($autoSvc | Select-Object -First 10 | ForEach-Object { $_.DisplayName }) -join $sep) $svcAdvice
}

# SSD TRIM 與磁碟最佳化排程
$trimOut = (fsutil behavior query DisableDeleteNotify 2>$null) -join "`n"
$trimNtfs = if ($trimOut -match 'NTFS DisableDeleteNotify\s*=\s*(\d)') { [int]$Matches[1] } else { $null }
$hasSsd = [bool](Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { "$($_.MediaType)" -eq 'SSD' })
$trimAdvice = Msg 'TRIM 讓 SSD 知道哪些空間已經不用，維持寫入速度與壽命。DisableDeleteNotify = 0 代表開啟（正常）。若是 1，請由系統管理員執行 fsutil behavior set DisableDeleteNotify 0 開啟。' 'TRIM tells the SSD which space is no longer used, keeping write speed and lifespan. DisableDeleteNotify = 0 means it is on (normal). If it is 1, an administrator can run fsutil behavior set DisableDeleteNotify 0 to turn it on.'
if ($null -eq $trimNtfs) { Add-Setting 'ssd-trim' 'SSD TRIM' (Msg '無法讀取（可能需要系統管理員）' 'unreadable (may need administrator)') 'unknown' $trimAdvice }
elseif ($trimNtfs -eq 0) { Add-Setting 'ssd-trim' 'SSD TRIM' (Msg '已開啟' 'on') 'ok' $trimAdvice ([ordered]@{ hasSsd = $hasSsd }) }
else {
    Add-Setting 'ssd-trim' 'SSD TRIM' (Msg '已關閉' 'off') $(if ($hasSsd) { 'notice' } else { 'ok' }) $trimAdvice ([ordered]@{ hasSsd = $hasSsd })
    if ($hasSsd) { Add-Finding 'warn' $areaPerf (Msg 'SSD 的 TRIM 被關閉' 'TRIM is turned off for the SSD') 'NTFS DisableDeleteNotify = 1' $trimAdvice }
}
$defragTask = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Defrag\' -TaskName 'ScheduledDefrag' -ErrorAction SilentlyContinue
$defragLast = if ($defragTask) { try { ($defragTask | Get-ScheduledTaskInfo -ErrorAction Stop).LastRunTime } catch { $null } } else { $null }
$defragAdvice = Msg '在「開始」搜尋「重組並最佳化磁碟機」，確認「排程最佳化」是開啟的（建議每週）。SSD 會執行 TRIM 而不是重組，不會傷硬碟。' 'Search Start for "Defragment and Optimize Drives" and make sure scheduled optimization is on (weekly is recommended). SSDs get TRIM instead of defragmentation, so this does not wear them out.'
if (-not $defragTask) { Add-Setting 'optimize-schedule' (Msg '磁碟最佳化排程' 'Drive optimization schedule') (Msg '無法讀取' 'unreadable') 'unknown' $defragAdvice }
else {
    $lastTxt = if ($defragLast -and $defragLast.Year -gt 2000) { $defragLast.ToString('yyyy-MM-dd') } else { Msg '沒有紀錄' 'never' }
    $on = "$($defragTask.State)" -ne 'Disabled'
    Add-Setting 'optimize-schedule' (Msg '磁碟最佳化排程' 'Drive optimization schedule') ($(if ($on) { Msg '已開啟' 'on' } else { Msg '已停用' 'disabled' }) + (Msg "，上次執行 $lastTxt" ", last run $lastTxt")) $(if ($on) { 'ok' } else { 'notice' }) $defragAdvice
    if (-not $on) { Add-Finding 'info' $areaPerf (Msg '磁碟最佳化排程被停用' 'Scheduled drive optimization is disabled') '' $defragAdvice }
}

# 背景應用程式（只管 Microsoft Store 應用程式；一般桌面程式要看開機啟動項目）
$bgPolicy = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' -Name LetAppsRunInBackground -ErrorAction SilentlyContinue).LetAppsRunInBackground
$bgGlobalOff = ((Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' -Name GlobalUserDisabled -ErrorAction SilentlyContinue).GlobalUserDisabled -eq 1) -or `
    ((Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' -Name BackgroundAppGlobalToggle -ErrorAction SilentlyContinue).BackgroundAppGlobalToggle -eq 0)
$bgApps = @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' -ErrorAction SilentlyContinue)
$bgOff = @($bgApps | Where-Object { $p = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue; $p.Disabled -eq 1 -or $p.DisabledByUser -eq 1 }).Count
$bgValue = if ($bgPolicy -eq 2) { Msg '群組原則禁止所有應用程式在背景執行' 'Group Policy blocks all apps from running in the background' } elseif ($bgGlobalOff) { Msg '已全部關閉' 'all turned off' } else { Msg "個別設定：$($bgApps.Count) 個應用程式中有 $bgOff 個已關閉背景執行" "per app: background activity turned off for $bgOff of $($bgApps.Count) apps" }
Add-Setting 'background-apps' (Msg '背景應用程式' 'Background apps') $bgValue 'ok' `
    (Msg '只影響 Microsoft Store 應用程式。在「設定 > 應用程式 > 已安裝的應用程式」點應用程式旁的「…> 進階選項」，把用不到的應用程式「背景應用程式權限」設為「永不」。一般桌面程式（例如通訊軟體、雲端硬碟）要從開機啟動項目或該程式的設定關閉。' 'This only affects Microsoft Store apps. In Settings > Apps > Installed apps, choose "... > Advanced options" next to an app and set "Background apps permissions" to Never for apps you do not need. Regular desktop programs (chat apps, cloud drives) are controlled from startup items or their own settings.') `
    ([ordered]@{ policy = $bgPolicy; globalOff = $bgGlobalOff; apps = $bgApps.Count; turnedOff = $bgOff })

# ---- 電池 ----
$areaBat = Msg '電池' 'Battery'
$battery = $null
if (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue) {
    $xml = Join-Path $SessionDir 'battery-report.xml'
    powercfg /batteryreport /xml /output "$xml" | Out-Null
    if (Test-Path $xml) {
        [xml]$bx = Get-Content -LiteralPath $xml -Raw
        $b = @($bx.BatteryReport.Batteries.Battery)[0]
        if ($b -and [double]$b.DesignCapacity -gt 0) {
            $health = [math]::Round([double]$b.FullChargeCapacity / [double]$b.DesignCapacity * 100, 1)
            $battery = [ordered]@{ designMWh = [int]$b.DesignCapacity; fullChargeMWh = [int]$b.FullChargeCapacity; healthPercent = $health; cycleCount = [int]$b.CycleCount }
            $capDetail = Msg "設計 $($b.DesignCapacity) mWh，目前滿充 $($b.FullChargeCapacity) mWh" "Design $($b.DesignCapacity) mWh, full charge now $($b.FullChargeCapacity) mWh"
            if ($health -lt 40) { Add-Finding 'critical' $areaBat (Msg "電池健康度只剩 $health%" "Battery health only $health%") $capDetail (Msg '建議更換電池；拔掉電源時可能突然斷電。' 'Replace the battery; the laptop may shut down suddenly when unplugged.') }
            elseif ($health -lt 60) { Add-Finding 'warn' $areaBat (Msg "電池健康度 $health%" "Battery health $health%") $capDetail (Msg '電池明顯老化，可考慮更換；非預期關機可能與此有關。' 'The battery is noticeably worn; consider replacing it. Unexpected shutdowns may be related.') }
        }
    }
}

# ---- 裝置 ----
$badDevices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -in 'Error', 'Degraded' } | ForEach-Object { [pscustomobject]@{ Status = "$($_.Status)"; Class = "$($_.Class)"; Name = $_.FriendlyName } })
foreach ($d in $badDevices) {
    $advice = if ($d.Name -match 'PANGP|VPN|Virtual|TAP|Wintun') { Msg 'VPN 或虛擬網卡在未連線時常顯示錯誤，通常可忽略。' 'VPN or virtual adapters often show errors while disconnected; usually safe to ignore.' } else { Msg '到裝置製造商網站更新驅動程式。' 'Update the driver from the device manufacturer''s website.' }
    Add-Finding 'info' (Msg '裝置' 'Devices') (Msg "裝置異常：$($d.Name)" "Device problem: $($d.Name)") (Msg "類別 $($d.Class)，狀態 $($d.Status)" "Class $($d.Class), status $($d.Status)") $advice
}

# ---- 防毒 ----
$areaSec = Msg '安全' 'Security'
$defender = $null
$mp = Get-MpComputerStatus -ErrorAction SilentlyContinue
if ($mp) {
    $defender = [ordered]@{ realTime = $mp.RealTimeProtectionEnabled; signatureVersion = $mp.AntivirusSignatureVersion; signatureUpdated = $mp.AntivirusSignatureLastUpdated.ToString('yyyy-MM-dd'); recentThreats = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Select-Object -Last 5 | ForEach-Object { "$($_.InitialDetectionTime) $($_.Resources -join ';')" }) }
    if (-not $mp.RealTimeProtectionEnabled) { Add-Finding 'critical' $areaSec (Msg 'Defender 即時保護已關閉' 'Defender real-time protection is off') '' (Msg '確認是否有其他防毒軟體；若沒有請開啟即時保護。' 'Check whether another antivirus is installed; if not, turn real-time protection on.') }
    if ($mp.AntivirusSignatureLastUpdated -lt (Get-Date).AddDays(-7)) { Add-Finding 'warn' $areaSec (Msg '病毒碼超過 7 天未更新' 'Virus definitions are more than 7 days old') (Msg "最後更新 $($defender.signatureUpdated)" "Last updated $($defender.signatureUpdated)") (Msg '執行 Windows Update 或在 Windows 安全性中更新。' 'Run Windows Update or update from Windows Security.') }
    if ($defender.recentThreats.Count) { Add-Finding 'warn' $areaSec (Msg "Defender 近期偵測到 $($defender.recentThreats.Count) 筆威脅" "Defender recently detected $($defender.recentThreats.Count) threats") ($defender.recentThreats -join ' | ') (Msg '到 Windows 安全性 > 保護歷程記錄確認是否已隔離。' 'Check Windows Security > Protection history to confirm they were quarantined.') }
}

# ---- 事件紀錄 ----
$areaStab = Msg '穩定性' 'Stability'
$since = (Get-Date).AddDays(-$EventDays)
$sysErrors = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = $since } -ErrorAction SilentlyContinue)
$errorsByProvider = @($sysErrors | Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { [pscustomobject]@{ Provider = $_.Name; Count = $_.Count } })
$shutdowns = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41; StartTime = (Get-Date).AddDays(-30) } -ErrorAction SilentlyContinue | ForEach-Object { $_.TimeCreated.ToString('yyyy-MM-dd HH:mm') })
if ($shutdowns.Count) { Add-Finding $(if ($shutdowns.Count -ge 3) { 'warn' } else { 'info' }) $areaStab (Msg "近 30 天有 $($shutdowns.Count) 次非預期關機" "$($shutdowns.Count) unexpected shutdowns in the last 30 days") ($shutdowns -join $sep) (Msg '可能是強制關機、電池耗盡或當機。若沒有強制關機的印象，請檢查電池與溫度。' 'Could be forced power-offs, a drained battery or crashes. If you don''t remember forcing a shutdown, check the battery and temperatures.') }
$bugchecks = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1001; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; StartTime = (Get-Date).AddDays(-30) } -ErrorAction SilentlyContinue)
if ($bugchecks.Count) { Add-Finding 'warn' $areaStab (Msg "近 30 天有 $($bugchecks.Count) 次藍色畫面" "$($bugchecks.Count) blue screens in the last 30 days") '' (Msg '記下停止代碼，檢查最近更新的驅動程式。' 'Note the stop code and check recently updated drivers.') }
$appCrashes = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $since } -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Properties[0].Value)" } | Group-Object | Sort-Object Count -Descending | Select-Object -First 8 | ForEach-Object { [pscustomobject]@{ App = $_.Name; Count = $_.Count } })
foreach ($a in $appCrashes) { if ($a.Count -ge 3) { Add-Finding 'info' $areaStab (Msg "$($a.App) 近 $EventDays 天當機 $($a.Count) 次" "$($a.App) crashed $($a.Count) times in the last $EventDays days") '' (Msg '更新或重新安裝該程式。' 'Update or reinstall the app.') } }

$wuCodes = @{
    '0x80073D02' = (Msg 'App 正在執行，無法更新；關閉該 App 後會自動重試' 'The app is running and cannot be updated; it retries automatically after the app is closed')
    '0x80070002' = (Msg '更新檔案遺失；可執行 Windows Update 疑難排解' 'Update files are missing; run the Windows Update troubleshooter')
    '0x800F0922' = (Msg '系統保留分割區空間不足或 VPN 干擾' 'System Reserved partition is too small, or a VPN is interfering')
    '0x80070643' = (Msg '安裝程式失敗，常見於 .NET 或 Defender 平台更新' 'Installer failure, common with .NET or Defender platform updates')
    '0x8024402C' = (Msg '連線或代理伺服器設定問題' 'Connection or proxy configuration problem')
    '0x80240034' = (Msg '下載失敗，通常稍後重試即可' 'Download failed; usually succeeds on retry')
}
$wuFailures = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WindowsUpdateClient'; Level = 2; StartTime = $since } -ErrorAction SilentlyContinue | ForEach-Object {
    $m = $_.Message
    $code = if ($m -match '0x[0-9A-Fa-f]{8}') { $Matches[0].ToUpper().Replace('0X', '0x') } else { '' }
    $upd = if ($m -match ':\s*(.+?)\.?\s*$') { $Matches[1] } else { '' }
    [pscustomobject]@{ Code = $code; Update = $upd }
} | Group-Object Code, Update | ForEach-Object { $f = $_.Group[0]; [pscustomobject]@{ Code = $f.Code; Update = $f.Update; Count = $_.Count; Meaning = $(if ($wuCodes.ContainsKey($f.Code)) { $wuCodes[$f.Code] } else { Msg '未知錯誤碼，請以錯誤碼搜尋微軟說明' 'Unknown error code; search Microsoft documentation for it' }) } })
$areaUpd = Msg '更新' 'Updates'
if ($wuFailures.Count) {
    $onlyInUse = -not ($wuFailures | Where-Object Code -ne '0x80073D02')
    $total = ($wuFailures | Measure-Object Count -Sum).Sum
    Add-Finding $(if ($onlyInUse) { 'info' } else { 'warn' }) $areaUpd (Msg "Windows Update 近 $EventDays 天有 $total 次安裝失敗" "Windows Update had $total failed installs in the last $EventDays days") `
        (($wuFailures | ForEach-Object { "$($_.Code) x$($_.Count): $($_.Meaning)" } | Select-Object -Unique) -join ' | ') `
        $(if ($onlyInUse) { Msg '都是「App 使用中」造成，關閉相關 App 後會自動更新，不需處理。' 'All caused by apps being in use; they update automatically once closed. No action needed.' } else { Msg '依錯誤碼說明處理，或執行 Windows Update 疑難排解。' 'Follow the error code guidance or run the Windows Update troubleshooter.' })
}
$netDriverErrors = @($sysErrors | Where-Object { $_.ProviderName -match '^(Netwtw|Netw|rt640x64|e1d|e1i|Netr|athw|mrvlpcie)' } | Group-Object ProviderName | ForEach-Object { [pscustomobject]@{ Provider = $_.Name; Count = $_.Count; Sample = (($_.Group[0].Message -replace '\s+', ' ')) } })
foreach ($e in $netDriverErrors) { Add-Finding 'info' (Msg '網路' 'Network') (Msg "網卡驅動 $($e.Provider) 有 $($e.Count) 筆錯誤" "Network driver $($e.Provider) logged $($e.Count) errors") $e.Sample (Msg '到筆電或網卡製造商網站更新網路驅動程式。' 'Update the network driver from the laptop or adapter manufacturer''s website.') }

$pendingReboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
if ($pendingReboot) { Add-Finding 'info' $areaUpd (Msg '有更新在等待重新開機' 'Updates are waiting for a restart') '' (Msg '找時間重新開機完成更新。' 'Restart when convenient to finish updating.') }
if ($uptimeH -gt 24 * 7) { Add-Finding 'info' (Msg '系統' 'System') (Msg "已連續開機 $uptimeH 小時" "Up for $uptimeH hours without a restart") '' (Msg '定期重新開機可以釋放記憶體並完成更新。' 'Restarting regularly frees memory and completes updates.') }

$order = @{ critical = 0; warn = 1; info = 2 }
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    uptimeHours = $uptimeH
    cpu = $cpu
    memory = [ordered]@{ usedPercent = $memUsedPct; commitPercent = $commitPct }
    memoryAnalysisFindings = $memFindings.Count  # 詳細資料在 memory.json（scan-memory.ps1）
    duplicateProcesses = $dup
    oldConsoleHosts = $oldConsoles
    disks = $disks
    battery = $battery
    badDevices = $badDevices
    defender = $defender
    systemErrorsByProvider = $errorsByProvider
    unexpectedShutdowns = $shutdowns
    appCrashes = $appCrashes
    windowsUpdateFailures = $wuFailures
    pendingReboot = $pendingReboot
    performanceSettings = $settings.ToArray()
    findings = @($findings | Sort-Object { $order[$_.Severity] })
}
Save-PccJson $result (Join-Path $SessionDir 'health.json')

$label = @{ critical = (Msg '嚴重' 'CRITICAL'); warn = (Msg '注意' 'WARN'); info = (Msg '資訊' 'INFO') }
$cCount = @($findings | Where-Object Severity -eq 'critical').Count; $wCount = @($findings | Where-Object Severity -eq 'warn').Count; $iCount = @($findings | Where-Object Severity -eq 'info').Count
Msg "健康檢查完成：嚴重 $cCount、注意 $wCount、資訊 $iCount" "Health check done: $cCount critical, $wCount warnings, $iCount info"
foreach ($f in $result.findings) { "[{0}] {1}: {2}" -f $label[$f.Severity], $f.Area, $f.Title; if ($f.Advice) { (Msg '       建議：' '       Advice: ') + $f.Advice } }
Msg '效能設定：' 'Performance settings:'
foreach ($s in $result.performanceSettings) { "  [{0}] {1}: {2}" -f $(if ($s.Status -eq 'notice') { Msg '建議看一下' 'check' } elseif ($s.Status -eq 'unknown') { Msg '無法讀取' 'unknown' } else { 'OK' }), $s.Name, $s.Value }
# 查詢指令（powercfg、fsutil 等）失敗不代表這個腳本失敗；桌面版以結束代碼判斷成功與否
$global:LASTEXITCODE = 0
