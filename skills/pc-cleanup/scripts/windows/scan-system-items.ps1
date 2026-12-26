# 唯讀：盤點系統層的大型項目（Windows.old、升級暫存、休眠檔、分頁檔、系統還原、WinSxS、傳遞最佳化、錯誤報告、記憶體傾印、縮圖快取），以及 Compact OS 的狀態。
# 這些都屬於 C 類：只能由使用者用 Windows 內建功能處理，或需要系統管理員；本腳本只量測與說明，不清理、不改設定。
# 需要系統管理員才能取得的數字，在一般權限下標成 needs-admin 並附上使用者自己查看的步驟，不會失敗。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 系統管理員執行時，DISM 分析元件存放區可能要 1～3 分鐘；不需要時可略過
    [switch]$SkipComponentStore,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$isAdmin = Test-PccIsAdmin
$sd = $env:SystemDrive; $sr = $env:SystemRoot
$items = New-Object System.Collections.Generic.List[object]

# Status：ok = 已量測；partial = 有子資料夾讀不到，數字是下限；needs-admin = 需要系統管理員才能查看；absent = 不存在；error = 查詢失敗
# Measure：measured = 實際加總檔案大小；lower-bound = 下限；reported = Windows 回報的數字；apparent = 表面大小（含硬連結，會高估）
function Add-Item {
    param([string]$Id, [string]$Name, [string]$Path, $Bytes, [string]$Status, [string]$Measure = 'measured', [string]$Method, [string]$Note = '', [string]$AdminSteps = '', $Extra = $null)
    $items.Add([pscustomobject]@{
        Id = $Id; Name = $Name; Path = $Path; Bytes = $(if ($null -ne $Bytes) { [int64]$Bytes } else { $null })
        Status = $Status; Measure = $Measure; Risk = 'C'; Method = $Method; Note = $Note; AdminSteps = $AdminSteps; Extra = $Extra
    })
}
function Measure-Folder {
    # 回傳 @{ Status; Bytes; Measure }；資料夾本身讀不到時為 needs-admin
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Status = 'absent'; Bytes = $null; Measure = 'measured' } }
    $r = Invoke-PccWalk -Root $Path
    if ($r.Dirs -eq 0) { return @{ Status = $(if ($isAdmin) { 'error' } else { 'needs-admin' }); Bytes = $null; Measure = 'measured' } }
    if ($r.Errors -gt 0) { return @{ Status = 'partial'; Bytes = $r.Bytes; Measure = 'lower-bound' } }
    @{ Status = 'ok'; Bytes = $r.Bytes; Measure = 'measured' }
}
function Get-SumBytes($Objects, [string]$Property) {
    # Measure-Object 在 Windows PowerShell 5.1 加總 Int64 屬性時可能丟出「Argument types do not match」，改用迴圈
    $sum = [int64]0; foreach ($o in $Objects) { if ($null -ne $o.$Property) { $sum += [int64]$o.$Property } }; $sum
}
function Get-DirFile {
    # 用目錄列舉取得檔案大小：pagefile.sys、hiberfil.sys 這類被系統鎖住的檔案無法開啟，但列舉資料夾時仍有大小
    param([string]$Dir, [string]$Pattern)
    try { @((New-Object System.IO.DirectoryInfo $Dir).GetFiles($Pattern)) } catch { @() }
}
$storageSteps = Msg '設定 > 系統 > 儲存空間 > 暫存檔案' 'Settings > System > Storage > Temporary files'
$adminShell = Msg '在開始功能表搜尋「終端機」，按右鍵選「以系統管理員身分執行」，再執行：' 'Search for "Terminal" in the Start menu, right-click it and choose "Run as administrator", then run: '

# ---- Windows.old 與升級暫存 ----
$m = Measure-Folder (Join-Path $sd 'Windows.old')
Add-Item 'windows-old' (Msg '先前的 Windows 安裝（Windows.old）' 'Previous Windows installation (Windows.old)') (Join-Path $sd 'Windows.old') $m.Bytes $m.Status $m.Measure `
    (Msg "$storageSteps，勾選「先前的 Windows 安裝」；或用磁碟清理的「清理系統檔」。" "$storageSteps, select ""Previous Windows installation(s)""; or Disk Cleanup > Clean up system files.") `
    (Msg '刪除後就不能退回前一版 Windows。Windows 會在升級一段時間後自動移除。不要直接刪資料夾（權限與連結很複雜）。' 'Once removed you cannot go back to the previous Windows version. Windows removes it automatically some time after the upgrade. Do not delete the folder by hand (permissions and links are complex).') `
    $(if ($m.Status -in 'needs-admin', 'partial') { Msg '在檔案總管對資料夾按右鍵 > 內容可看到大小；或用「設定 > 系統 > 儲存空間 > 暫存檔案」查看。' 'Right-click the folder in File Explorer > Properties to see its size, or check Settings > System > Storage > Temporary files.' } else { '' })
foreach ($u in @(@{ id = 'windows-bt'; dir = '$WINDOWS.~BT' }, @{ id = 'windows-ws'; dir = '$WINDOWS.~WS' })) {
    $p = Join-Path $sd $u.dir
    $m = Measure-Folder $p
    Add-Item $u.id (Msg "Windows 升級暫存（$($u.dir)）" "Windows upgrade temp files ($($u.dir))") $p $m.Bytes $m.Status $m.Measure `
        (Msg "$storageSteps，勾選「暫存 Windows 安裝檔案」或「Windows 升級記錄檔」；或用磁碟清理的「清理系統檔」。" "$storageSteps, select ""Temporary Windows installation files"" or ""Windows upgrade log files""; or Disk Cleanup > Clean up system files.") `
        (Msg '升級或安裝功能更新時留下的暫存。升級正在進行（例如等待重新開機）時不要清。' 'Temporary files left by upgrades or feature updates. Do not clean while an upgrade is in progress (for example, waiting for a restart).') `
        $(if ($m.Status -in 'needs-admin', 'partial') { Msg '用「設定 > 系統 > 儲存空間 > 暫存檔案」查看大小。' 'Check the size in Settings > System > Storage > Temporary files.' } else { '' })
}

# ---- 休眠檔、分頁檔 ----
$hib = Get-DirFile "$sd\" 'hiberfil.sys' | Select-Object -First 1
$hibEnabled = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name HibernateEnabled -ErrorAction SilentlyContinue).HibernateEnabled
$fastStartup = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -ErrorAction SilentlyContinue).HiberbootEnabled
Add-Item 'hiberfil' (Msg '休眠檔（hiberfil.sys）' 'Hibernation file (hiberfil.sys)') "$sd\hiberfil.sys" $(if ($hib) { $hib.Length } else { $null }) $(if ($hib) { 'ok' } else { 'absent' }) 'reported' `
    (Msg '不能直接刪。不需要「休眠」與「快速啟動」時，可由系統管理員執行 powercfg /h off（會刪除 hiberfil.sys）；只想保留快速啟動可改用 powercfg /h /type reduced 縮小。之後用 powercfg /h on 可恢復。' 'Do not delete it directly. If you need neither Hibernate nor Fast Startup, an administrator can run powercfg /h off (removes hiberfil.sys); to keep Fast Startup only, powercfg /h /type reduced shrinks it. powercfg /h on turns it back on.') `
    (Msg '關閉休眠會一併停用「快速啟動」，開機可能稍慢；筆電闔上蓋子時也不能休眠，只能睡眠。' 'Turning hibernation off also disables Fast Startup, so booting may be slightly slower, and laptops can only sleep, not hibernate.') '' `
    ([ordered]@{ hibernateEnabled = $hibEnabled; fastStartupEnabled = $fastStartup })
foreach ($d in Get-PccDriveSnapshot) {
    foreach ($f in @(Get-DirFile "$($d.Drive)\" 'pagefile.sys') + @(Get-DirFile "$($d.Drive)\" 'swapfile.sys')) {
        # 多顆磁碟都可能有分頁檔，Id 加上磁碟代號（pagefile-c、swapfile-d）才不會重複
        Add-Item (($f.Name.ToLowerInvariant() -replace '\.sys$', '') + '-' + $d.Drive.Substring(0, 1).ToLowerInvariant()) $(if ($f.Name -ieq 'pagefile.sys') { Msg "分頁檔（$($d.Drive)\pagefile.sys）" "Page file ($($d.Drive)\pagefile.sys)" } else { Msg "交換檔（$($d.Drive)\swapfile.sys）" "Swap file ($($d.Drive)\swapfile.sys)" }) $f.FullName $f.Length 'ok' 'reported' `
            (Msg '不要刪除。大小由 Windows 自動管理；真的要調整，請在「系統內容 > 進階 > 效能 設定 > 進階 > 虛擬記憶體」修改，一般建議維持「自動管理」。' 'Do not delete it. Windows manages its size automatically; if you must change it, use System Properties > Advanced > Performance Settings > Advanced > Virtual memory. Keeping "Automatically manage" is generally recommended.') `
            (Msg '分頁檔太小或關閉時，記憶體用完會讓程式當掉，也無法產生當機傾印。' 'A page file that is too small or disabled can make programs crash when memory runs out and prevents crash dumps.')
    }
}

# ---- 系統還原點與陰影複製 ----
$vssMethod = Msg '控制台 > 系統 > 系統保護 > 選擇磁碟 > 設定：調整「最大使用量」或刪除這個磁碟的所有還原點；或用磁碟清理 > 清理系統檔 > 其他選項 > 系統還原與陰影複製 > 清理（保留最新一個）。' 'Control Panel > System > System protection > pick the drive > Configure: lower "Max Usage" or delete all restore points for the drive; or Disk Cleanup > Clean up system files > More Options > System Restore and Shadow Copies > Clean up (keeps the most recent one).'
$vssNote = Msg '還原點是系統出問題時退回的依據，建議至少保留最新的一個。' 'Restore points let you roll back when the system breaks; keep at least the most recent one.'
if ($isAdmin) {
    try {
        $vols = @{}; Get-CimInstance Win32_Volume -ErrorAction Stop | ForEach-Object { $vols[$_.DeviceID] = $(if ($_.DriveLetter) { $_.DriveLetter } else { $_.Name }) }
        $ss = @(Get-CimInstance Win32_ShadowStorage -ErrorAction Stop)
        $snapCount = @(Get-CimInstance Win32_ShadowCopy -ErrorAction SilentlyContinue).Count
        $per = @($ss | ForEach-Object { $vid = "$($_.Volume.DeviceID)"; [pscustomobject]@{ Volume = $(if ($vols[$vid]) { $vols[$vid] } else { $vid }); UsedBytes = [int64]$_.UsedSpace; AllocatedBytes = [int64]$_.AllocatedSpace; MaxBytes = [int64]$_.MaxSpace } })
        Add-Item 'shadow-storage' (Msg '系統還原點與陰影複製' 'System restore points and shadow copies') "$sd\System Volume Information" (Get-SumBytes $per 'UsedBytes') 'ok' 'reported' $vssMethod $vssNote '' ([ordered]@{ snapshots = $snapCount; volumes = $per })
    } catch { Add-Item 'shadow-storage' (Msg '系統還原點與陰影複製' 'System restore points and shadow copies') "$sd\System Volume Information" $null 'error' 'reported' $vssMethod $vssNote $_.Exception.Message }
} else {
    Add-Item 'shadow-storage' (Msg '系統還原點與陰影複製' 'System restore points and shadow copies') "$sd\System Volume Information" $null 'needs-admin' 'reported' $vssMethod $vssNote `
        ((Msg "需要系統管理員才能查看。$adminShell" "Administrator rights are needed to view this. $adminShell") + 'vssadmin list shadowstorage')
}

# ---- WinSxS 元件存放區 ----
$wsxMethod = Msg "$storageSteps，勾選「Windows Update 清理」；或由系統管理員執行 Dism.exe /Online /Cleanup-Image /StartComponentCleanup。不要直接刪 WinSxS 裡的檔案，會讓 Windows 無法更新或修復。" "$storageSteps, select ""Windows Update Cleanup""; or an administrator runs Dism.exe /Online /Cleanup-Image /StartComponentCleanup. Never delete files inside WinSxS directly: Windows could no longer update or repair itself."
$wsxNote = Msg '檔案總管與資料夾大小會把和 Windows 共用的硬連結重複計算，看起來比實際大很多；以 DISM 的「元件存放區的實際大小」為準。' 'File Explorer and folder sizes count hard links shared with Windows more than once, so it looks much bigger than it is; trust DISM''s "Actual Size of Component Store".'
$wsxPath = Join-Path $sr 'WinSxS'
if (-not $isAdmin) {
    Add-Item 'winsxs' (Msg 'WinSxS 元件存放區' 'WinSxS component store') $wsxPath $null 'needs-admin' 'reported' $wsxMethod $wsxNote `
        ((Msg "需要系統管理員才能分析（只分析、不會改動）。$adminShell" "Administrator rights are needed for the analysis (it only analyzes; nothing is changed). $adminShell") + 'Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore')
} elseif ($SkipComponentStore) {
    Add-Item 'winsxs' (Msg 'WinSxS 元件存放區' 'WinSxS component store') $wsxPath $null 'skipped' 'reported' $wsxMethod $wsxNote ''
} else {
    $dism = & "$sr\System32\Dism.exe" /English /Online /Cleanup-Image /AnalyzeComponentStore 2>&1 | Out-String
    $get = { param($label) if ($dism -match "$label\s*:\s*([\d\.,]+)\s*(KB|MB|GB|TB)") { [int64]([double]($Matches[1] -replace ',', '') * @{ KB = 1KB; MB = 1MB; GB = 1GB; TB = 1TB }[$Matches[2]]) } else { $null } }
    $actual = & $get 'Actual Size of Component Store'
    $extra = [ordered]@{
        explorerSizeBytes = (& $get 'Windows Explorer Reported Size of Component Store')
        sharedWithWindowsBytes = (& $get 'Shared with Windows'); backupsAndDisabledBytes = (& $get 'Backups and Disabled Features'); cacheAndTempBytes = (& $get 'Cache and Temporary Data')
        cleanupRecommended = $(if ($dism -match 'Component Store Cleanup Recommended\s*:\s*(\w+)') { $Matches[1] -eq 'Yes' } else { $null })
    }
    Add-Item 'winsxs' (Msg 'WinSxS 元件存放區' 'WinSxS component store') $wsxPath $actual $(if ($null -ne $actual) { 'ok' } else { 'error' }) 'reported' $wsxMethod $wsxNote '' $extra
}

# ---- 傳遞最佳化快取 ----
$doBytes = $null; $doStatus = 'error'
if (Get-Command Get-DeliveryOptimizationPerfSnap -ErrorAction SilentlyContinue) {
    try { $doBytes = [int64](Get-DeliveryOptimizationPerfSnap -ErrorAction Stop -WarningAction SilentlyContinue).CacheSizeBytes; $doStatus = 'ok' } catch { $doStatus = 'error' }
}
Add-Item 'delivery-optimization' (Msg '傳遞最佳化快取' 'Delivery Optimization cache') "$sr\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache" $doBytes $doStatus 'reported' `
    (Msg "$storageSteps，勾選「傳遞最佳化檔案」。" "$storageSteps, select ""Delivery Optimization Files"".") `
    (Msg 'Windows Update 與 Microsoft Store 下載時暫存、分享給其他電腦的檔案；Windows 會自動清理，刪了也會在需要時重新下載。' 'Files cached by Windows Update and the Microsoft Store for sharing with other PCs; Windows cleans them up automatically and re-downloads when needed.')

# ---- Windows 錯誤報告 ----
$werMethod = Msg "$storageSteps，勾選「Windows 錯誤報告與意見反應診斷」；或用磁碟清理的「系統錯誤報告」。" "$storageSteps, select ""Windows error reports and feedback diagnostics""; or Disk Cleanup > System error reports."
$werNote = Msg '程式當機時留下的報告，送出後就沒有用處；正在排查某個程式當機時可先保留。' 'Reports left when programs crash; they are of no use once sent. Keep them while you are troubleshooting a crashing program.'
$m = Measure-Folder (Join-Path $env:ProgramData 'Microsoft\Windows\WER')
Add-Item 'wer-system' (Msg 'Windows 錯誤報告（系統）' 'Windows Error Reporting (system)') (Join-Path $env:ProgramData 'Microsoft\Windows\WER') $m.Bytes $m.Status $m.Measure $werMethod $werNote $(if ($m.Status -in 'needs-admin', 'partial') { Msg '部分資料夾需要系統管理員才能讀取；用「設定 > 系統 > 儲存空間 > 暫存檔案」查看。' 'Some folders need administrator rights; check Settings > System > Storage > Temporary files.' } else { '' })
$m = Measure-Folder (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER')
Add-Item 'wer-user' (Msg 'Windows 錯誤報告（使用者）' 'Windows Error Reporting (user)') (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER') $m.Bytes $m.Status $m.Measure $werMethod $werNote

# ---- 記憶體傾印 ----
$dumpMethod = Msg '磁碟清理 > 清理系統檔，勾選「系統錯誤記憶體傾印檔案」與「系統錯誤小型記憶體傾印檔案」。' 'Disk Cleanup > Clean up system files, select "System error memory dump files" and "System error minidump files".'
$dumpNote = Msg '藍色畫面時產生，用來找出原因的驅動程式；最近有藍色畫面、正在排查時先保留。' 'Created on blue screens and used to find the faulty driver; keep them if you are investigating recent blue screens.'
$m = Measure-Folder (Join-Path $sr 'Minidump')
Add-Item 'minidump' (Msg '小型記憶體傾印（Minidump）' 'Minidumps') (Join-Path $sr 'Minidump') $m.Bytes $m.Status $m.Measure $dumpMethod $dumpNote $(if ($m.Status -eq 'needs-admin') { (Msg "需要系統管理員才能查看。$adminShell" "Administrator rights are needed to view this. $adminShell") + "Get-ChildItem $sr\Minidump" } else { '' })
$md = Get-DirFile $sr 'MEMORY.DMP' | Select-Object -First 1
Add-Item 'memory-dmp' (Msg '完整記憶體傾印（MEMORY.DMP）' 'Full memory dump (MEMORY.DMP)') (Join-Path $sr 'MEMORY.DMP') $(if ($md) { $md.Length } else { $null }) $(if ($md) { 'ok' } else { 'absent' }) 'reported' $dumpMethod $dumpNote

# ---- 縮圖快取 ----
$thumbDir = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer'
$thumbs = @(Get-DirFile $thumbDir 'thumbcache_*.db')
Add-Item 'thumbcache' (Msg '縮圖快取（thumbcache_*.db）' 'Thumbnail cache (thumbcache_*.db)') "$thumbDir\thumbcache_*.db" $(if ($thumbs.Count) { Get-SumBytes $thumbs 'Length' } else { $null }) $(if ($thumbs.Count) { 'ok' } else { 'absent' }) 'measured' `
    (Msg "$storageSteps，勾選「縮圖」；或用磁碟清理的「縮圖」。" "$storageSteps, select ""Thumbnails""; or Disk Cleanup > Thumbnails.") `
    (Msg '檔案總管開啟時檔案被占用，Windows 內建清理會處理；之後瀏覽圖片資料夾時會重新產生，第一次會比較慢。' 'The files are locked while File Explorer runs; the built-in cleanup handles that. Thumbnails are regenerated when you browse picture folders, which is slower the first time.')

# ---- Compact OS（壓縮 Windows 系統檔） ----
# 不是要刪除的項目，而是一個設定：把 Windows 系統檔以壓縮方式存放，可省下數 GB。只查詢目前狀態，不改設定。
# compact /compactos:query 的輸出會依系統語言不同，只認得英文時才直接判斷；其他語言再用系統檔是否被壓縮（WOF）輔助判斷。
$coState = 'unknown'; $coOut = ''
try {
    $coOut = (& "$sr\System32\compact.exe" /compactos:query 2>&1 | Out-String).Trim()
    if ($coOut -match 'not in the Compact state') { $coState = 'not-compact' }
    elseif ($coOut -match 'is in the Compact state') { $coState = 'compact' }
} catch { $coOut = $_.Exception.Message }
if ($coState -eq 'unknown') {
    # Compact OS 用 WOF 壓縮系統檔，被壓縮的檔案會帶 reparse point 屬性；一般安裝時系統檔不會有
    # 開機必要的檔案不會被壓縮，所以看幾個一般的系統檔
    $probes = @(foreach ($f in 'explorer.exe', 'System32\shell32.dll', 'System32\WindowsPowerShell\v1.0\powershell.exe') { Get-Item -LiteralPath (Join-Path $sr $f) -Force -ErrorAction SilentlyContinue })
    if ($probes.Count) { $coState = $(if (@($probes | Where-Object { Test-PccReparsePoint $_ }).Count) { 'likely-compact' } else { 'likely-not-compact' }) }
}
$sysFree = (Get-PccDriveSnapshot | Where-Object { $_.Drive -eq $sd } | Select-Object -First 1)
Add-Item 'compact-os' (Msg 'Compact OS（壓縮 Windows 系統檔）' 'Compact OS (compress Windows system files)') $sd $null $(if ($coState -eq 'unknown') { 'error' } else { 'ok' }) 'reported' `
    ((Msg "由系統管理員執行 compact.exe /CompactOS:always 開啟，compact.exe /CompactOS:never 關閉。$adminShell" "An administrator turns it on with compact.exe /CompactOS:always and off with compact.exe /CompactOS:never. $adminShell") + 'compact.exe /CompactOS:query') `
    (Msg 'Microsoft 的資料（Windows 10 1607）顯示可省下約 2.75～4.75 GB，實際依系統而定。代價是讀取系統檔時要解壓縮，舊電腦可能稍慢；主要建議給系統磁碟很小或快滿的電腦。已經是壓縮狀態就不用再做。' 'Microsoft''s figures (Windows 10 version 1607) show about 2.75 to 4.75 GB saved; the actual amount depends on the system. The cost is decompressing system files when they are read, which may be slightly slower on old PCs; it is mainly worth it when the system drive is small or nearly full. Nothing to do if it is already on.') `
    '' ([ordered]@{ state = $coState; systemDriveFreeBytes = $(if ($sysFree) { $sysFree.FreeBytes } else { $null }); systemDriveSizeBytes = $(if ($sysFree) { $sysFree.SizeBytes } else { $null }); queryOutput = $(if ($coOut.Length -gt 300) { $coOut.Substring(0, 300) } else { $coOut }) })

$known = @($items | Where-Object { $null -ne $_.Bytes -and $_.Id -notmatch '^(pagefile|swapfile)(-|$)' })
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    isAdmin = $isAdmin
    items = $items.ToArray()
    # 分頁檔、交換檔不能清，不算進「可由使用者處理」的合計
    knownBytes = (Get-SumBytes $known 'Bytes')
    needsAdmin = @($items | Where-Object Status -eq 'needs-admin' | ForEach-Object { $_.Id })
}
Save-PccJson $result (Join-Path $SessionDir 'system-items.json')

$statusLabel = @{ ok = ''; partial = (Msg '（下限，部分讀不到）' ' (lower bound, partly unreadable)'); 'needs-admin' = (Msg '需要管理員才能查看' 'needs admin to view'); absent = (Msg '不存在' 'not present'); error = (Msg '查詢失敗' 'query failed'); skipped = (Msg '已略過' 'skipped') }
"{0,-40} {1,12}  {2}" -f (Msg '項目（C 類）' 'Item (category C)'), (Msg '大小' 'Size'), (Msg '狀態' 'Status')
foreach ($i in $items) { "{0,-40} {1,12}  {2}" -f $i.Name, $(if ($null -ne $i.Bytes) { Format-PccSize $i.Bytes } else { '—' }), $statusLabel[$i.Status] }
Msg "可由使用者用內建功能處理的合計（不含分頁檔）：$(Format-PccSize $result.knownBytes)" "Total the user can handle with built-in tools (excluding page/swap files): $(Format-PccSize $result.knownBytes)"
if (-not $isAdmin) { Msg '目前不是系統管理員：標示「需要管理員才能查看」的項目請依 AdminSteps 自己查看，不要嘗試提權。' 'Not running as administrator: for items marked "needs admin to view", follow AdminSteps yourself; do not try to elevate.' }
# 查詢指令（powercfg、fsutil 等）失敗不代表這個腳本失敗；桌面版以結束代碼判斷成功與否
$global:LASTEXITCODE = 0
