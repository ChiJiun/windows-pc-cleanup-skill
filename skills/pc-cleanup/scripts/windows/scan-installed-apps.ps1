# 唯讀：列出已安裝的程式（Uninstall 登錄機碼：HKLM 64 位元、HKLM 32 位元、HKCU），附上大小與「最後使用」的線索，
# 讓使用者判斷哪些又大又久沒用的程式可以解除安裝。只列出，不解除安裝、不執行任何 UninstallString。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 不量測安裝資料夾的實際大小（只用登錄中的估計值），比較快
    [switch]$SkipFolderSize,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$isAdmin = Test-PccIsAdmin

$keys = @(
    @{ Scope = 'HKLM64'; Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' },
    @{ Scope = 'HKLM32'; Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' },
    @{ Scope = 'HKCU'; Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' }
)
$raw = foreach ($k in $keys) {
    foreach ($sub in @(Get-ChildItem -LiteralPath $k.Path -ErrorAction SilentlyContinue)) {
        $p = Get-ItemProperty -LiteralPath $sub.PSPath -ErrorAction SilentlyContinue
        if (-not $p -or -not $p.DisplayName) { continue }
        # 系統元件、更新與修補程式不是使用者會解除安裝的「程式」
        if ($p.SystemComponent -eq 1 -or $p.ParentKeyName -or $p.ReleaseType -in 'Update', 'Hotfix', 'Security Update' -or $p.DisplayName -match '\(KB\d{6,}\)') { continue }
        [pscustomobject]@{ Scope = $k.Scope; Key = $sub.PSChildName; P = $p }
    }
}

function ConvertTo-PccDate([string]$s) {
    if ($s -match '^(\d{4})(\d{2})(\d{2})$') { try { return ([datetime]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])).ToString('yyyy-MM-dd') } catch { } }
    return $null
}
function Get-InstallDir($p) {
    # 優先用 InstallLocation；沒有時用 DisplayIcon 指向的程式所在資料夾
    # （排除 Windows Installer 的圖示快取，以及 ProgramData\Package Cache 裡的安裝程式備份：那裡只有安裝檔，不是程式本身）
    $loc = "$($p.InstallLocation)".Trim().Trim('"').TrimEnd('\')
    if ($loc -and (Test-Path -LiteralPath $loc -PathType Container)) { return $loc }
    $icon = "$($p.DisplayIcon)".Trim()
    if ($icon -match '^"?([A-Za-z]:\\[^",]+\.exe)') {
        $dir = Split-Path $Matches[1] -Parent
        if ($dir -notmatch '\\Windows\\Installer|\\Package Cache\\' -and (Test-Path -LiteralPath $dir -PathType Container)) { return $dir }
    }
    return $null
}

# ---- 最後使用的線索 ----
# 1. UserAssist（HKCU，一般權限可讀）：從開始功能表、桌面、檔案總管啟動的程式會記錄最後啟動時間與次數。
#    從命令列、其他程式或開機自動啟動的不會記錄；只記錄目前這個使用者。路徑以 ROT13 編碼，開頭可能是已知資料夾的 GUID。
$known = @{
    '{6D809377-6AF0-444B-8957-A3773F02200E}' = $env:ProgramW6432; '{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}' = ${env:ProgramFiles(x86)}
    '{905E63B6-C1BF-494E-B29C-65B732D3D21A}' = $env:ProgramFiles; '{F38BF404-1D43-42F2-9305-67DE0B28FC23}' = $env:SystemRoot
    '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}' = "$env:SystemRoot\System32"; '{D65231B0-B2F1-4857-A4CE-A8E7C6EA7D27}' = "$env:SystemRoot\SysWOW64"
    '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}' = $env:LOCALAPPDATA; '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}' = $env:APPDATA
    '{62AB5D82-FDC1-4DC3-A9DD-070D1D495D97}' = $env:ProgramData
}
function ConvertFrom-Rot13([string]$s) {
    -join ($s.ToCharArray() | ForEach-Object {
        $c = [int]$_
        if ($c -ge 65 -and $c -le 90) { [char](65 + ($c - 65 + 13) % 26) } elseif ($c -ge 97 -and $c -le 122) { [char](97 + ($c - 97 + 13) % 26) } else { $_ }
    })
}
$userAssist = New-Object System.Collections.Generic.List[object]
foreach ($g in @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\UserAssist' -ErrorAction SilentlyContinue)) {
    $ck = Get-Item -LiteralPath (Join-Path $g.PSPath 'Count') -ErrorAction SilentlyContinue
    if (-not $ck) { continue }
    foreach ($vn in $ck.GetValueNames()) {
        $data = $ck.GetValue($vn)
        if ($data -isnot [byte[]] -or $data.Length -lt 68) { continue }
        $ft = [BitConverter]::ToInt64($data, 60)
        if ($ft -le 0) { continue }
        $path = ConvertFrom-Rot13 $vn
        if ($path -match '^(\{[0-9A-Fa-f-]{36}\})(.*)$' -and $known.ContainsKey($Matches[1].ToUpperInvariant())) { $path = $known[$Matches[1].ToUpperInvariant()] + $Matches[2] }
        if ($path -notmatch '^[A-Za-z]:\\') { continue }
        try { $when = [datetime]::FromFileTime($ft) } catch { continue }
        $userAssist.Add([pscustomobject]@{ Path = $path.ToLowerInvariant(); When = $when; Runs = [BitConverter]::ToInt32($data, 4) })
    }
}
# 先依每一層上層資料夾建索引（每個資料夾只留最新的一筆），之後每個程式只要查一次，不用逐筆比對
$uaByDir = @{}
foreach ($u in $userAssist) {
    $d = Split-Path $u.Path -Parent
    while ($d -and $d -notmatch '^[a-z]:\\?$') {
        if (-not $uaByDir.ContainsKey($d) -or $uaByDir[$d].When -lt $u.When) { $uaByDir[$d] = $u }
        $d = Split-Path $d -Parent
    }
}
# 2. Prefetch（C:\Windows\Prefetch）：任何方式執行的程式都會留下 .pf，修改時間約等於最後執行時間；需要系統管理員才能讀取。
$prefetch = @{}
$prefetchStatus = 'needs-admin'
try {
    foreach ($pf in (New-Object System.IO.DirectoryInfo (Join-Path $env:SystemRoot 'Prefetch')).GetFiles('*.pf')) {
        if ($pf.Name -match '^(.+\.EXE)-[0-9A-F]{8}\.pf$') {
            $exe = $Matches[1].ToLowerInvariant()
            if (-not $prefetch.ContainsKey($exe) -or $prefetch[$exe] -lt $pf.LastWriteTime) { $prefetch[$exe] = $pf.LastWriteTime }
        }
    }
    $prefetchStatus = 'ok'
} catch { $prefetchStatus = $(if ($isAdmin) { 'unavailable' } else { 'needs-admin' }) }

$sizeCache = @{}
$apps = foreach ($r in $raw) {
    $p = $r.P
    $dir = Get-InstallDir $p
    $dirKey = if ($dir) { $dir.ToLowerInvariant() } else { $null }
    # 安裝資料夾的實際大小：只量一般的程式資料夾，不量磁碟根目錄、Windows、使用者資料夾本身這類位置
    $folderBytes = $null
    if ($dir -and -not $SkipFolderSize -and $dir -notmatch '^[A-Za-z]:\\?$' -and $dirKey -ne $env:SystemRoot.ToLowerInvariant() -and $dirKey -ne $env:USERPROFILE.ToLowerInvariant() -and $dirKey -notlike ($env:SystemRoot.ToLowerInvariant() + '\*')) {
        if (-not $sizeCache.ContainsKey($dirKey)) { $sizeCache[$dirKey] = [int64](Invoke-PccWalk -Root $dir).Bytes }
        $folderBytes = $sizeCache[$dirKey]
    }
    $last = $null
    if ($dirKey) {
        $ua = $uaByDir[$dirKey]
        if ($ua) { $last = [ordered]@{ date = $ua.When.ToString('yyyy-MM-dd'); source = 'UserAssist'; runs = $ua.Runs } }
        if ($prefetch.Count) {
            $exes = @(Get-ChildItem -LiteralPath $dir -Filter *.exe -File -Force -ErrorAction SilentlyContinue | Select-Object -First 50 | ForEach-Object { $_.Name.ToLowerInvariant() })
            $pfWhen = $exes | Where-Object { $prefetch.ContainsKey($_) } | ForEach-Object { $prefetch[$_] } | Sort-Object -Descending | Select-Object -First 1
            if ($pfWhen -and (-not $last -or $pfWhen.ToString('yyyy-MM-dd') -gt $last.date)) { $last = [ordered]@{ date = $pfWhen.ToString('yyyy-MM-dd'); source = 'Prefetch'; runs = $null } }
        }
    }
    $folderWrite = $null
    if ($dir) { $folderWrite = (Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime }
    [pscustomobject]@{
        Name = "$($p.DisplayName)".Trim(); Publisher = "$($p.Publisher)".Trim(); Version = "$($p.DisplayVersion)".Trim()
        InstallDate = ConvertTo-PccDate "$($p.InstallDate)"
        EstimatedBytes = $(if ($p.EstimatedSize -as [int64]) { [int64]$p.EstimatedSize * 1KB } else { $null })
        FolderBytes = $folderBytes
        InstallLocation = $dir
        # 安裝資料夾是 junction 時，實際占用的是目標所在的磁碟
        Drive = $(if ($dir) { $rp = Resolve-PccRealPath $dir; if ($rp -match '^([A-Za-z]:)') { $Matches[1].ToUpper() } else { $null } } else { $null })
        HasUninstallString = [bool]("$($p.UninstallString)".Trim() -or "$($p.QuietUninstallString)".Trim())
        WindowsInstaller = ($p.WindowsInstaller -eq 1)
        Scope = $r.Scope; RegistryKey = $r.Key
        LastUsed = $last
        FolderLastWrite = $(if ($folderWrite) { $folderWrite.ToString('yyyy-MM-dd') } else { $null })
    }
}
# 同一個程式同時登記在多個位置時只留一筆
$apps = @($apps | Group-Object { "$($_.Name)|$($_.Version)|$($_.InstallLocation)" } | ForEach-Object { $_.Group[0] })
# 資料夾共用或互相包含時（例如 Office 各元件共用同一個資料夾、Steam 資料夾裡含遊戲），大小會重複，標出來避免加總
foreach ($a in $apps) {
    $a | Add-Member -NotePropertyName SharesFolderWith -NotePropertyValue @() -Force
    $a | Add-Member -NotePropertyName InsideFolderOf -NotePropertyValue $null -Force
    if (-not $a.InstallLocation) { continue }
    $me = $a.InstallLocation.ToLowerInvariant()
    $a.SharesFolderWith = @($apps | Where-Object { $_ -ne $a -and $_.InstallLocation -and $_.InstallLocation.ToLowerInvariant() -eq $me } | ForEach-Object { $_.Name })
    $a.InsideFolderOf = ($apps | Where-Object { $_.InstallLocation -and $me.StartsWith($_.InstallLocation.ToLowerInvariant() + '\') } | Sort-Object { $_.InstallLocation.Length } -Descending | Select-Object -First 1 | ForEach-Object { $_.Name })
}
# 安裝資料夾量到 0（例如只剩捷徑或讀不到）時改用登錄的估計值
$sizeOf = { param($a) if ($a.FolderBytes -gt 0) { $a.FolderBytes } elseif ($null -ne $a.EstimatedBytes) { $a.EstimatedBytes } else { 0 } }
$apps = @($apps | Sort-Object @{ e = { & $sizeOf $_ }; Descending = $true }, Name)

$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    isAdmin = $isAdmin
    count = $apps.Count
    apps = $apps
    lastUsedSources = [ordered]@{
        userAssist = [ordered]@{ status = 'ok'; entries = $userAssist.Count; note = (Msg '只記錄目前使用者從開始功能表、桌面或檔案總管啟動的程式；命令列、其他程式或開機自動啟動的不會記錄。清除過活動記錄後會變少。' 'Only records programs the current user started from the Start menu, desktop or File Explorer; launches from the command line, other programs or at startup are not recorded. Clearing activity history removes entries.') }
        prefetch = [ordered]@{ status = $prefetchStatus; note = (Msg '任何方式執行都會留下紀錄，但只保留最近的上千筆，而且需要系統管理員才能讀取。' 'Records every way a program is run, but keeps only the most recent entries (about a thousand) and needs administrator rights to read.') }
        folderLastWrite = [ordered]@{ status = 'ok'; note = (Msg '安裝資料夾內最新的修改時間，只代表程式或更新程式最後寫入的時間，不代表最後使用；僅供參考。' 'The newest modification time inside the install folder. It only shows when the program or its updater last wrote there, not when it was last used; treat it as a weak hint.') }
    }
    notes = @(
        (Msg '沒有「最後使用」不代表沒用過：可能是從命令列、捷徑以外的方式或開機時啟動。' 'No "last used" date does not mean never used: it may have been started from the command line or at startup.'),
        (Msg 'EstimatedBytes 是安裝程式自己登記的估計值，常常不準或沒有；FolderBytes 是安裝資料夾的實際大小（不含 AppData 裡的資料）。' 'EstimatedBytes is the installer''s own estimate and is often wrong or missing; FolderBytes is the measured size of the install folder (excluding data in AppData).'),
        (Msg 'SharesFolderWith／InsideFolderOf 不為空時，FolderBytes 和其他程式重複（例如 Steam 的資料夾包含遊戲），不要直接相加。' 'When SharesFolderWith or InsideFolderOf is set, FolderBytes overlaps with another program (for example, the Steam folder contains its games); do not add them up.'),
        (Msg 'Microsoft Store 應用程式不在這份清單裡，請到「設定 > 應用程式 > 已安裝的應用程式」查看。' 'Microsoft Store apps are not in this list; see Settings > Apps > Installed apps.'),
        (Msg '要解除安裝時，一律用「設定 > 應用程式 > 已安裝的應用程式」或該程式的官方解除安裝程式，不要直接刪資料夾。' 'To uninstall, always use Settings > Apps > Installed apps or the program''s own uninstaller; never delete the folder directly.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'installed-apps.json')

$never = Msg '（無紀錄）' '(no record)'
Msg "已安裝程式 $($apps.Count) 個（依大小排序，前 30 個）：" "$($apps.Count) installed programs (largest 30 by size):"
"{0,10}  {1,-12} {2,-12} {3}" -f (Msg '大小' 'Size'), (Msg '安裝日期' 'Installed'), (Msg '最後使用' 'Last used'), (Msg '名稱' 'Name')
foreach ($a in ($apps | Select-Object -First 30)) {
    $sz = & $sizeOf $a
    $lu = if ($a.LastUsed) { "$($a.LastUsed.date)" } else { $never }
    "{0,10}  {1,-12} {2,-12} {3}" -f $(if ($sz) { Format-PccSize $sz } else { '—' }), $(if ($a.InstallDate) { $a.InstallDate } else { '—' }), $lu, $a.Name
}
if ($prefetchStatus -ne 'ok') { Msg '最後使用時間只來自 UserAssist；Prefetch 需要系統管理員才能讀取，所以從命令列或開機啟動的程式可能顯示無紀錄。' 'Last-used dates come only from UserAssist; Prefetch needs administrator rights, so programs started from the command line or at startup may show no record.' }
