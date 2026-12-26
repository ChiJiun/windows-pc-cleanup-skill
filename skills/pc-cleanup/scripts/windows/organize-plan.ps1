# 唯讀：為某個資料夾（預設「下載」）產生整理計畫 CSV，不會搬動任何檔案。
# 計畫內容：依類型分類、文件再依主題分類、敏感檔集中、重複檔／已解壓縮的壓縮檔／安裝檔送資源回收筒、子資料夾集中。
# 下載中的檔案（.crdownload、.part 等）與 MinAgeMinutes 分鐘內剛修改過的檔案、資料夾不列入計畫，避免弄壞正在進行的下載或解壓縮。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [string]$Root = (Join-Path $env:USERPROFILE 'Downloads'),
    [string]$RulesFile,
    # 只有使用者明確同意整理系統、程式或使用者根資料夾時才加
    [switch]$AllowUnsafeRoot,
    # 這麼多分鐘內修改過的檔案與資料夾視為「還在寫入」，不列入計畫（0 表示不檢查）
    [ValidateRange(0, 100000)][int]$MinAgeMinutes = 10,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
# Windows PowerShell 5.1 在 param 預設值中取不到 $PSScriptRoot，所以在這裡補
if (-not $RulesFile) { $RulesFile = Get-PccDefaultRulesFile }
$SessionDir = Get-PccSessionDir $SessionDir
# 先只用字串與磁碟代號確認在本機固定磁碟上（UNC、網路磁碟機、路徑上指到外部的連結都不接受），通過後才解析路徑；
# -AllowUnsafeRoot 不會放寬這一項
$rootWhy = Get-PccUnsafePathReason (ConvertTo-PccArgPath $Root)
if ($rootWhy) { throw (Msg "只能整理本機固定磁碟上的資料夾：$Root（$rootWhy）" "Only folders on a local fixed drive can be organized: $Root ($rootWhy)") }
$Root = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\')

# 擋下危險的整理目標：磁碟根目錄、使用者資料夾本身或它的上層、系統與程式資料夾、預設使用者設定檔、
# .ssh／.gnupg、AppData（只允許 Temp 底下的子資料夾）。判斷規則在 common.ps1 的 Get-PccUnsafeReason（與刪除腳本共用）。
$unsafe = Get-PccTargetUnsafeReason $Root 'Organize'
if ($unsafe -and -not $AllowUnsafeRoot) {
    throw (Msg "不建議整理這個位置：$Root（$unsafe）。整理會把子資料夾整批搬走，可能讓程式或系統壞掉。請改指定 Downloads、Desktop 這類資料夾；確定要整理時，先取得使用者明確同意再加 -AllowUnsafeRoot。" "Refusing to organize this location: $Root ($unsafe). Organizing moves whole subfolders and can break programs or Windows. Pick a folder such as Downloads or Desktop; if you really must, get the user's explicit consent first and add -AllowUnsafeRoot.")
}
$rules = Read-PccJson $RulesFile
if (-not $rules) { throw (Msg "讀不到規則檔：$RulesFile" "Cannot read rules file: $RulesFile") }

$sensitive = ($rules.topics | Where-Object { $_.name -eq $rules.sensitiveTopic } | Select-Object -First 1).pattern
function Get-TypeName([string]$ext) {
    $e = $ext.TrimStart('.').ToLower()
    foreach ($t in $rules.types) { if ($t.extensions -contains $e) { return $t.name } }
    return $rules.otherType
}
function Get-Topic([string]$name) {
    foreach ($t in $rules.topics) { if ($name -match $t.pattern) { return $t.name } }
    return $rules.fallbackTopic
}

# _quarantine 是桌面版建議的隔離資料夾名稱（<root>\_quarantine），搬走的話前一次的還原會找不到隔離的項目
$reserved = @($rules.types | ForEach-Object { $_.name }) + @($rules.otherType, $rules.subfolders.target, $rules.logFolder, '_quarantine')
# 每種語言的內建規則都要保留，避免換語言重新整理時，把另一種語言的分類資料夾與還原紀錄整批搬走
foreach ($rf in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..\..\assets') -Filter 'organize-rules*.json' -ErrorAction SilentlyContinue) {
    $r2 = Read-PccJson $rf.FullName
    if ($r2) { $reserved += @($r2.types | ForEach-Object { $_.name }) + @($r2.otherType, $r2.subfolders.target, $r2.logFolder) }
}
$reserved = @($reserved | Where-Object { $_ } | Select-Object -Unique)
# 含有整理紀錄或還原腳本的資料夾（例如自訂規則的紀錄資料夾）也一律不搬，否則舊的還原指令會失效
function Test-OrganizeLogFolder([string]$Dir) {
    [bool](Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'organize-undo.ps1' -or $_.Name -like 'organize-log-*.csv' } | Select-Object -First 1)
}
# 下載中或剛寫入的項目：瀏覽器與下載工具的暫存副檔名，或在 MinAgeMinutes 分鐘內修改過（規則檔沒有設定時用內建清單）
$busyExt = @(if ($rules.inProgress -and $rules.inProgress.extensions) { $rules.inProgress.extensions } else { 'crdownload', 'part', 'partial', 'opdownload', 'download', 'tmp', '!ut', 'bc!', 'aria2' }) | ForEach-Object { "$_".TrimStart('.').ToLowerInvariant() }
$recentCut = (Get-Date).AddMinutes(-$MinAgeMinutes)
function Test-PccBusy([System.IO.FileSystemInfo]$Item) {
    if ($MinAgeMinutes -gt 0 -and $Item.LastWriteTime -gt $recentCut) { return $true }
    ($Item -isnot [System.IO.DirectoryInfo]) -and ($busyExt -contains $Item.Extension.TrimStart('.').ToLowerInvariant())
}
$busyCount = 0
$files = @(Get-ChildItem -LiteralPath $Root -File -Force | Where-Object { $_.Name -ne 'desktop.ini' } | Where-Object { if (Test-PccBusy $_) { $busyCount++; $false } else { $true } })
$plan = New-Object System.Collections.Generic.List[object]
$handled = @{}
function Add-Plan($Source, $Action, $Dest, $Reason, $Category, $Keep = '') {
    # Keep：重複檔要保留的那一份，執行前會重新確認它還在、內容相同
    $plan.Add([pscustomobject]@{ Source = $Source; Action = $Action; Dest = $Dest; Reason = $Reason; Category = $Category; Keep = $Keep })
    $handled[$Source] = $true
}

# 1) 內容完全相同的重複檔（先比大小、再比 SHA256），每組保留檔名最清楚的一份。
# 讀不到的檔案（例如被其他程式鎖住）沒有 SHA256，不能互相當成相同：不參與比對，也不列入計畫、留在原地，最後只說明有幾個（不印檔名）
$unreadCount = 0
if ($rules.duplicates.recycle) {
    $score = { param($n) $s = 0.0; if ($n -match '\(\d+\)') { $s -= 10 }; if ($n -match '^(下載|download|untitled|未命名)') { $s -= 20 }; $s + $n.Length / 1000 }
    $files | Group-Object Length | Where-Object { $_.Count -gt 1 -and [int64]$_.Name -gt 0 } | ForEach-Object { $_.Group } |
        ForEach-Object { [pscustomobject]@{ F = $_; H = (Get-PccFileSha256 -LiteralPath $_.FullName -ErrorAction SilentlyContinue) } } |
        Where-Object { if ($_.H) { $true } else { $unreadCount++; $handled[$_.F.FullName] = $true; $false } } |
        Group-Object H | Where-Object Count -gt 1 | ForEach-Object {
            $sorted = @($_.Group | Sort-Object @{ Expression = { & $score $_.F.Name }; Descending = $true }, @{ Expression = { $_.F.Name } })
            $keep = $sorted[0].F
            $sorted | Select-Object -Skip 1 | ForEach-Object { Add-Plan $_.F.FullName 'Recycle' '' (Msg "與「$($keep.Name)」內容完全相同（SHA256 $($_.H.Substring(0, 12))…）" "identical to `"$($keep.Name)`" (SHA256 $($_.H.Substring(0, 12))…)") (Msg '重複檔' 'Duplicate') $keep.FullName }
        }
}

foreach ($f in $files) {
    if ($handled[$f.FullName]) { continue }
    $type = Get-TypeName $f.Extension
    if ($rules.extractedArchives.recycle -and $type -eq $rules.archiveType -and (Test-Path -LiteralPath (Join-Path $Root $f.BaseName) -PathType Container)) {
        Add-Plan $f.FullName 'Recycle' '' (Msg "已有同名解壓縮資料夾「$($f.BaseName)」" "already extracted to folder `"$($f.BaseName)`"") (Msg '已解壓縮的壓縮檔' 'Extracted archive'); continue
    }
    if ($rules.installers.recycle -and $type -eq $rules.installerType -and -not ($rules.installers.keepPattern -and $f.Name -match $rules.installers.keepPattern)) {
        Add-Plan $f.FullName 'Recycle' '' (Msg '安裝檔（需要時可重新下載）' 'installer (can be downloaded again if needed)') (Msg '安裝檔' 'Installer'); continue
    }
    if ($sensitive -and $f.Name -match $sensitive) {
        $sub = Join-Path $rules.documentType $rules.sensitiveTopic
    } elseif ($type -eq $rules.documentType) {
        $sub = Join-Path $rules.documentType (Get-Topic $f.Name)
    } else { $sub = $type }
    Add-Plan $f.FullName 'Move' (Join-Path (Join-Path $Root $sub) $f.Name) '' $sub
}

if ($rules.subfolders.move) {
    Get-ChildItem -LiteralPath $Root -Directory -Force | Where-Object { $reserved -notcontains $_.Name -and -not (Test-OrganizeLogFolder $_.FullName) } |
        Where-Object { if (Test-PccBusy $_) { $busyCount++; $false } else { $true } } | ForEach-Object {
        Add-Plan $_.FullName 'Move' (Join-Path (Join-Path $Root $rules.subfolders.target) $_.Name) (Msg '子資料夾集中' 'gather subfolders') $rules.subfolders.target
    }
}

$out = Join-Path $SessionDir ("organize-plan-{0}.csv" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
# -NoTypeInformation 只在 Windows PowerShell 5.1 需要；新版 PowerShell 7 會對它發出過時警告（警告文字跟著系統語言，會混進輸出）
$csvArgs = @{ Encoding = 'UTF8' }; if ($PSVersionTable.PSVersion.Major -lt 6) { $csvArgs.NoTypeInformation = $true }
$plan | Export-Csv -LiteralPath $out @csvArgs
Msg "計畫：$out（共 $($plan.Count) 筆，沒有搬動任何檔案）" "Plan: $out ($($plan.Count) entries; nothing was moved)"
Msg '— 搬移 —' '— Move —'
$plan | Where-Object Action -eq 'Move' | Group-Object Category | Sort-Object Name | ForEach-Object { "  {0,-24} {1,4}" -f $_.Name, $_.Count }
Msg '— 送資源回收筒 —' '— Remove (Recycle Bin) —'
$plan | Where-Object Action -eq 'Recycle' | Group-Object Category | ForEach-Object { "  {0,-24} {1,4}" -f $_.Name, $_.Count }
if ($busyCount) { Msg "略過 $busyCount 個下載中或 $MinAgeMinutes 分鐘內剛修改過的項目（沒有列入計畫，等它們寫完再整理）。" "Skipped $busyCount items that are still downloading or were modified in the last $MinAgeMinutes minutes (not in the plan; organize them once they are finished)." }
# 用不中斷的錯誤寫出（結束代碼仍是 0）：桌面版、CLI 與 MCP 依錯誤的數量提示「結果可能不完整或不正確」
if ($unreadCount) { Write-Error -ErrorAction Continue -Message (Msg "有 $unreadCount 個檔案讀不到（可能被其他程式鎖住），沒有參與重複比對，也沒有列入計畫，會留在原地。關閉使用它們的程式後可以再產生一次計畫。" "$unreadCount files could not be read (another program may have them locked); they were not compared for duplicates, are not in the plan and stay where they are. Close the program using them and create the plan again to include them.") }
$sens = @($plan | Where-Object { $_.Category -like "*$($rules.sensitiveTopic)" })
# 敏感檔的檔名不印出來（避免進入對話紀錄），只提示數量與去處；請使用者自己打開計畫 CSV 查看
if ($sens.Count) { Msg "⚠ 偵測到 $($sens.Count) 個疑似敏感檔（只比對檔名，未開啟），會集中到「$(Join-Path $rules.documentType $rules.sensitiveTopic)」。檔名請使用者自己在計畫 CSV 的 Category 欄查看。" "⚠ Found $($sens.Count) possibly sensitive files (matched by name only, not opened); they will be gathered in `"$(Join-Path $rules.documentType $rules.sensitiveTopic)`". Ask the user to check the names themselves in the Category column of the plan CSV." }
