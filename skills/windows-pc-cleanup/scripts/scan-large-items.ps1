# 唯讀：找大型檔案，並列出各磁碟根目錄（含系統磁碟）、使用者資料夾、AppData\Local、Windows 資料夾底下各子資料夾的大小。
# 每個根目錄只走訪一次，同時算出大型檔案與資料夾大小。不跟隨 junction／符號連結，避免重複計算或計到別的磁碟。
# 掃整顆磁碟仍可能要數分鐘，建議在背景執行。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [string[]]$Roots,
    [int]$MinSizeMB = 500,
    [int]$Top = 40,
    # 只影響「大型檔案」清單：符合的路徑不列出（資料夾大小仍會計入）
    [string[]]$ExcludePattern = @('\\AppData\\Local\\Temp\\'),
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$t0 = Get-Date

# 預設掃描所有本機固定磁碟的根目錄（包含系統磁碟；使用者資料夾在系統磁碟底下，不需要另外掃）
if (-not $Roots) { $Roots = @(Get-PccDriveSnapshot | ForEach-Object { "$($_.Drive)\" }) }
# 只掃本機固定磁碟：先只用字串與磁碟代號檢查（UNC、網路磁碟機、路徑上指到外部的連結都不接受），通過後才解析路徑。
# 指定的位置全部被拒時就不掃，不會改掃預設範圍
$skippedRoots = New-Object System.Collections.Generic.List[object]
$Roots = @(foreach ($r in $Roots) {
    $why = Get-PccUnsafePathReason (ConvertTo-PccArgPath $r)
    if ($why) { $skippedRoots.Add([pscustomobject]@{ Path = $r; Reason = $why }) } else { $r }
})

# 展開 junction 後去掉重複或被其他根目錄包含的項目，避免同一個位置算兩次
$norm = { param($p) $p.TrimEnd('\').ToLowerInvariant() }
$resolved = @(foreach ($r in $Roots) {
    $real = Resolve-PccRealPath $r
    if ($real) { [pscustomobject]@{ Root = $r; Real = $(if ($real -match '^[A-Za-z]:$') { "$real\" } else { $real }) } }
})
$walkRoots = @(foreach ($x in $resolved) {
    $k = & $norm $x.Real
    $inside = $resolved | Where-Object { $o = & $norm $_.Real; $o -ne $k -and $k.StartsWith($o + '\') }
    if (-not $inside) { $x }
}) | Sort-Object { & $norm $_.Real } -Unique

# 拆出子資料夾大小的上層：每個根目錄、使用者資料夾、AppData\Local、Windows 資料夾
$breakdown = @($walkRoots | ForEach-Object { $_.Real }) + @($env:USERPROFILE, $env:LOCALAPPDATA, $env:SystemRoot) | Where-Object { $_ } | Select-Object -Unique
# 完全不進入的位置：資源回收筒（另由 scan-cleanup-targets 統計）、系統還原資料（一般權限讀不到，用 scan-system-items 查）
$skip = @(Get-PccDriveSnapshot | ForEach-Object { "$($_.Drive)\`$Recycle.Bin"; "$($_.Drive)\System Volume Information" })
# 系統管理的檔案：不能直接刪，報告中要另外標示（處理方式見 scan-system-items）
$systemFiles = 'pagefile.sys', 'hiberfil.sys', 'swapfile.sys', 'memory.dmp'

$min = [int64]$MinSizeMB * 1MB
$exclude = if ($ExcludePattern) { ($ExcludePattern | Where-Object { $_ }) -join '|' } else { '' }
$big = New-Object System.Collections.Generic.List[object]
$folders = New-Object System.Collections.Generic.List[object]
$totals = New-Object System.Collections.Generic.List[object]
foreach ($w in $walkRoots) {
    $r = Invoke-PccWalk -Root $w.Real -MinBigBytes $min -Breakdown $breakdown -Skip $skip
    foreach ($f in $r.BigFiles) {
        if ($exclude -and $f.Path -match $exclude) { continue }
        $leaf = [System.IO.Path]::GetFileName($f.Path).ToLowerInvariant()
        $big.Add([pscustomobject]@{ Path = $f.Path; Bytes = [int64]$f.Bytes; LastWrite = $(if ($f.LastWrite -eq [datetime]::MinValue) { '' } else { $f.LastWrite.ToString('yyyy-MM-dd') }); SystemFile = ($systemFiles -contains $leaf) })
    }
    foreach ($b in $r.Buckets) { $folders.Add([pscustomobject]@{ Parent = $b.Parent; Path = $b.Path; LooseFiles = $b.LooseFiles; Bytes = [int64]$b.Bytes; Files = [int64]$b.Files }) }
    $totals.Add([pscustomobject]@{
        Root = $w.Real; Bytes = [int64]$r.Bytes; Files = [int64]$r.Files; Dirs = [int64]$r.Dirs
        UnreadableDirs = $r.Errors; SkippedLinks = $r.SkippedLinks
        CloudOnlyBytes = [int64]$r.CloudOnlyBytes; CloudOnlyFiles = [int64]$r.CloudOnlyFiles
        Seconds = [math]::Round($r.Seconds, 1); UnreadableSamples = @($r.DeniedSamples)
    })
}

$rootSet = @($walkRoots | ForEach-Object { & $norm $_.Real })
$isRootChild = { param($x) $rootSet -contains (& $norm $x.Parent) }
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    roots = @($walkRoots | ForEach-Object { $_.Real }); minSizeMB = $MinSizeMB
    # 沒有掃描的位置（不在本機固定磁碟上，或路徑上的連結指到外部）與原因
    skippedRoots = $skippedRoots.ToArray()
    isAdmin = (Test-PccIsAdmin)
    durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    largeFiles = @($big | Sort-Object Bytes -Descending | Select-Object -First $Top)
    # 各根目錄底下的子資料夾（沿用舊欄位名稱；LooseFiles = true 表示直接放在根目錄的檔案合計，例如 pagefile.sys）
    rootFolders = @($folders | Where-Object { & $isRootChild $_ } | Sort-Object Bytes -Descending)
    # 使用者資料夾、AppData\Local、Windows 資料夾底下的子資料夾
    folderBreakdown = @($folders | Where-Object { -not (& $isRootChild $_) } | Sort-Object Parent, @{ e = 'Bytes'; Descending = $true })
    rootTotals = $totals.ToArray()
    notes = @(
        (Msg '一般權限讀不到的資料夾（UnreadableDirs）不計入大小，數字是下限；以系統管理員執行才會完整。' 'Folders unreadable with normal rights (UnreadableDirs) are not counted, so sizes are lower bounds; run as administrator for complete numbers.'),
        (Msg 'Windows 資料夾（特別是 WinSxS）有大量硬連結，同一份資料會被算多次，大小會高估；實際用量見 scan-system-items 的元件存放區。' 'The Windows folder (especially WinSxS) has many hard links, so the same data is counted more than once and the size is overstated; see the component store in scan-system-items for the real figure.'),
        (Msg '只存在雲端（OneDrive 等「僅線上」）的檔案不占本機空間，不計入大小（CloudOnlyBytes）。' 'Cloud-only files (OneDrive "online-only" and similar) take no local space and are not counted (CloudOnlyBytes).'),
        (Msg '資源回收筒與 System Volume Information 不走訪：前者見 scan-cleanup-targets，後者（系統還原點）見 scan-system-items。' 'The Recycle Bin and System Volume Information are not walked: see scan-cleanup-targets for the former and scan-system-items (restore points) for the latter.'),
        (Msg 'Data Deduplication（重複資料刪除）磁碟區上的大小是邏輯大小，會高估實際佔用；以磁碟的已用空間為準。' 'Sizes on Data Deduplication volumes are logical sizes and overstate actual usage; go by the drive''s used space.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'large-items.json')

# 文字輸出：總計放在最前面，整體控制在約 5800 字內（桌面版只把前 6000 字交給模型）。
# 超過時不是從最後面截掉，而是每一段（大型檔案、根目錄資料夾、各上層的子資料夾）都保留最大的幾項：從項目最多的那一段開始，一次拿掉它最小的一項。
$head = New-Object System.Collections.Generic.List[string]
foreach ($t in $result.rootTotals) {
    $head.Add((Msg "$($t.Root)：$(Format-PccSize $t.Bytes)、$($t.Files) 個檔案，耗時 $($t.Seconds) 秒；讀不到的資料夾 $($t.UnreadableDirs) 個，略過連結 $($t.SkippedLinks) 個" "$($t.Root): $(Format-PccSize $t.Bytes), $($t.Files) files in $($t.Seconds) s; $($t.UnreadableDirs) unreadable folders, $($t.SkippedLinks) links skipped"))
}
foreach ($sk in $skippedRoots) { $head.Add((Msg "略過（不在本機固定磁碟上，或路徑上的連結指到別處）：$($sk.Path)（$($sk.Reason)）" "Skipped (not on a local fixed drive, or a link on the path leads elsewhere): $($sk.Path) ($($sk.Reason))")) }
$head.Add((Msg "總耗時 $($result.durationSeconds) 秒" "Total time: $($result.durationSeconds) s"))
$sysMark = Msg '（系統檔，不能直接刪）' ' (system file, do not delete directly)'
$looseLabel = Msg '（直接放在這裡的檔案）' '(files directly in this folder)'
$folderLine = { param($f) "  {0,10}  {1}{2}" -f (Format-PccSize $f.Bytes), $f.Path, $(if ($f.LooseFiles) { " $looseLabel" } else { '' }) }
# 每一段：標題 + 依大小排好的各行
$sections = New-Object System.Collections.Generic.List[object]
$sections.Add([pscustomobject]@{ Title = (Msg "大於 $MinSizeMB MB 的檔案（前 $Top 個）:" "Files larger than $MinSizeMB MB (top $Top):")
    Rows = [System.Collections.Generic.List[string]]@($result.largeFiles | ForEach-Object { "  {0,10}  {1}  {2}{3}" -f (Format-PccSize $_.Bytes), $_.LastWrite, $_.Path, $(if ($_.SystemFile) { $sysMark } else { '' }) }) })
if ($result.rootFolders) {
    $sections.Add([pscustomobject]@{ Title = (Msg '根目錄資料夾大小:' 'Top-level folder sizes:'); Rows = [System.Collections.Generic.List[string]]@($result.rootFolders | Select-Object -First 30 | ForEach-Object { & $folderLine $_ }) })
}
foreach ($g in ($result.folderBreakdown | Group-Object Parent)) {
    $sections.Add([pscustomobject]@{ Title = (Msg "$($g.Name) 底下最大的資料夾:" "Largest folders under $($g.Name):"); Rows = [System.Collections.Generic.List[string]]@($g.Group | Select-Object -First 10 | ForEach-Object { & $folderLine $_ }) })
}
# 每行連換行符號（CRLF）一起算；「另有 N 行未顯示」那一行先依實際的文字長度保留空間（N 以五位數計）
$moreLine = { param($n) Msg "…另有 $n 行未顯示（每一段只留最大的幾項），完整清單見 large-items.json" "...$n more lines not shown (each section keeps its largest items); see large-items.json for the full list" }
$budget = 5800 - ((& $moreLine 99999).Length + 2); $omitted = 0
$used = 0; foreach ($l in $head) { $used += $l.Length + 2 }; foreach ($s in $sections) { $used += $s.Title.Length + 2; foreach ($l in $s.Rows) { $used += $l.Length + 2 } }
while ($used -gt $budget) {
    $longest = $null; foreach ($s in $sections) { if ($s.Rows.Count -gt 3 -and (-not $longest -or $s.Rows.Count -gt $longest.Rows.Count)) { $longest = $s } }
    if (-not $longest) { break }
    $last = $longest.Rows.Count - 1
    $used -= $longest.Rows[$last].Length + 2; $longest.Rows.RemoveAt($last); $omitted++
}
$head
foreach ($s in $sections) { $s.Title; $s.Rows }
if ($omitted) { & $moreLine $omitted }
