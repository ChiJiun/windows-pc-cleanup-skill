# 不依賴 Pester 的測試，Windows PowerShell 5.1 與 PowerShell 7 都能跑。
# 所有測試都在暫存資料夾中進行，不會動到使用者的檔案。
$ErrorActionPreference = 'Stop'
# 既有測試比對中文輸出，固定用 zh-TW；英文版另有一段測試（子程序會繼承這個環境變數）
$env:PCC_LANG = 'zh-TW'
$repo = Split-Path $PSScriptRoot -Parent
$scripts = Join-Path $repo 'skills\windows-pc-cleanup\scripts'
. (Join-Path $scripts 'common.ps1')
$ps = (Get-Process -Id $PID).Path
$script:failures = 0; $script:passes = 0
function Assert($cond, $msg) { if ($cond) { $script:passes++; Write-Host "  PASS  $msg" } else { $script:failures++; Write-Host "  FAIL  $msg" -ForegroundColor Red } }
function Run([string]$name, [string[]]$argv) {
    $ErrorActionPreference = 'Continue'
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scripts $name) @argv 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Write-Host "  （$name 結束代碼 $LASTEXITCODE）`n$out" -ForegroundColor Yellow }
    $out
}

function G {
    # 在測試裡直接執行 git；git 會把進度寫到 stderr，所以不用 Stop
    $ErrorActionPreference = 'Continue'
    $o = & git @args 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Write-Host "  （git $($args -join ' ') 結束代碼 $LASTEXITCODE）`n$o" -ForegroundColor Yellow }
    $o
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("pcc-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    Write-Host '== 語法與編碼 =='
    foreach ($f in Get-ChildItem (Join-Path $repo 'skills') -Recurse -Filter *.ps1) {
        $errs = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
        Assert ($errs.Count -eq 0) "$($f.Name) 可以解析"
        $bytes = [IO.File]::ReadAllBytes($f.FullName)
        $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $nonAscii = @($bytes | Where-Object { $_ -gt 127 }).Count -gt 0
        Assert ((-not $nonAscii) -or $hasBom) "$($f.Name) 含非 ASCII 字元時有 UTF-8 BOM"
    }
    $rules = Read-PccJson (Join-Path $repo 'skills\windows-pc-cleanup\assets\organize-rules.default.json')
    Assert ($null -ne $rules -and $rules.topics.Count -gt 0) '預設整理規則是合法 JSON'
    foreach ($t in $rules.topics) { try { [void]('x' -match $t.pattern); $ok = $true } catch { $ok = $false }; Assert $ok "主題「$($t.name)」的 pattern 是合法正規表示式" }

    Write-Host '== 版本號一致 =='
    $versions = [ordered]@{
        'common.ps1'      = $script:PccVersion
        'plugin.json'     = (Read-PccJson (Join-Path $repo '.claude-plugin\plugin.json')).version
        'package.json'    = (Read-PccJson (Join-Path $repo 'app\package.json')).version
        'tauri.conf.json' = (Read-PccJson (Join-Path $repo 'app\src-tauri\tauri.conf.json')).version
        'Cargo.toml'      = $(if ((Get-Content -LiteralPath (Join-Path $repo 'app\src-tauri\Cargo.toml') -Raw) -match '(?m)^version\s*=\s*"([^"]+)"') { $Matches[1] })
    }
    Assert (@($versions.Values | Select-Object -Unique).Count -eq 1 -and $versions['common.ps1']) "skill、外掛與桌面版的版本號一致（$(($versions.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')）"

    Write-Host '== Get-PccDirStats 不跟隨 junction =='
    $real = Join-Path $work 'real'; $scan = Join-Path $work 'scan'
    New-Item -ItemType Directory -Path $real, $scan | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $real 'big.bin'), (New-Object byte[] 4096))
    [IO.File]::WriteAllBytes((Join-Path $scan 'small.bin'), (New-Object byte[] 100))
    New-Item -ItemType Junction -Path (Join-Path $scan 'link') -Target $real | Out-Null
    $s = Get-PccDirStats $scan
    Assert ($s.Bytes -eq 100) "只計算實體檔案（得到 $($s.Bytes)，預期 100）"
    Assert ($s.SkippedLinks -eq 1) '略過 1 個 junction'
    Assert ((Resolve-PccRealPath (Join-Path $scan 'link')) -eq $real) 'Resolve-PccRealPath 回傳 junction 目標'

    Write-Host '== new-session / log-action =='
    $session = (Run 'new-session.ps1' @('-Root', (Join-Path $work 'sessions'))).Trim()
    Assert (Test-Path (Join-Path $session 'baseline.json')) 'new-session 建立 baseline.json'
    Run 'log-action.ps1' @('-SessionDir', $session, '-Category', '測試', '-Action', '<script>alert(1)</script>', '-BytesFreed', '1234', '-Result', 'done', '-Reversible', 'no') | Out-Null
    Run 'log-action.ps1' @('-SessionDir', $session, '-Category', '測試', '-Action', '待決定項目', '-Result', 'pending') | Out-Null
    $acts = @(Read-PccActions $session)
    Assert ($acts.Count -eq 2) 'actions.jsonl 有 2 筆'
    Assert ($acts[0].bytesFreed -eq 1234 -and $acts[0].category -eq '測試') '欄位與中文正確寫入'

    Write-Host '== clean-old-files 試跑與執行 =='
    $tmp = Join-Path $work 'tmpdir'; New-Item -ItemType Directory -Path (Join-Path $tmp 'keep'), (Join-Path $tmp 'sub') | Out-Null
    $old = Join-Path $tmp 'sub\old.txt'; $new = Join-Path $tmp 'new.txt'; $kept = Join-Path $tmp 'keep\old2.txt'
    'a' | Set-Content $old; 'b' | Set-Content $new; 'c' | Set-Content $kept
    (Get-Item $old).LastWriteTime = (Get-Date).AddDays(-30); (Get-Item $kept).LastWriteTime = (Get-Date).AddDays(-30)
    (Get-Item (Join-Path $tmp 'sub')).LastWriteTime = (Get-Date).AddDays(-30)
    Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', $tmp, '-OlderThanDays', '7', '-ExcludeTopLevel', 'keep') | Out-Null
    Assert (Test-Path $old) '試跑模式不刪除'
    Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', $tmp, '-OlderThanDays', '7', '-ExcludeTopLevel', 'keep', '-Apply') | Out-Null
    Assert (-not (Test-Path $old)) '刪除舊檔'
    Assert (Test-Path $new) '保留新檔'
    Assert (Test-Path $kept) '保留排除資料夾中的舊檔'
    Assert (-not (Test-Path (Join-Path $tmp 'sub'))) '移除變空的舊資料夾'
    Assert (@(Get-ChildItem $session -Filter 'clean-old-files-*.log').Count -eq 1) '留下逐檔明細'

    Write-Host '== clear-folder 遇到執行中的程式會中止 =='
    $cache = Join-Path $work 'cache'; New-Item -ItemType Directory -Path $cache | Out-Null; 'x' | Set-Content (Join-Path $cache 'a.tmp')
    $selfName = (Get-Process -Id $PID).ProcessName
    Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $cache, '-ProcessNames', $selfName, '-Apply') | Out-Null
    Assert (Test-Path (Join-Path $cache 'a.tmp')) '程式執行中時不刪除'
    Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $cache, '-Apply') | Out-Null
    Assert ((Test-Path $cache) -and -not (Test-Path (Join-Path $cache 'a.tmp'))) '清空內容但保留資料夾'

    Write-Host '== clear-folder 不跟進 junction，唯讀檔也能清 =='
    $outside = Join-Path $work 'outside'; New-Item -ItemType Directory -Path $outside | Out-Null
    'keep' | Set-Content (Join-Path $outside 'precious.txt')
    $jcache = Join-Path $work 'jcache'; New-Item -ItemType Directory -Path (Join-Path $jcache 'sub') | Out-Null
    'x' | Set-Content (Join-Path $jcache 'sub\a.tmp')
    $roFile = Join-Path $jcache 'readonly.tmp'; 'r' | Set-Content $roFile; (Get-Item $roFile).IsReadOnly = $true
    New-Item -ItemType Junction -Path (Join-Path $jcache 'link') -Target $outside | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $jcache 'sub\deep-link') -Target $outside | Out-Null
    Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $jcache, '-Apply') | Out-Null
    Assert (Test-Path (Join-Path $outside 'precious.txt')) 'junction 指向的內容沒有被刪除（第一層與深層的 junction）'
    Assert ((Test-Path $jcache) -and @(Get-ChildItem -LiteralPath $jcache -Force).Count -eq 0) '快取內容（含 junction 本身與唯讀檔）都清空'
    $treeDir = Join-Path $work 'tree'; New-Item -ItemType Directory -Path (Join-Path $treeDir 'a\b') | Out-Null
    'x' | Set-Content (Join-Path $treeDir 'a\b\c.txt')
    New-Item -ItemType Junction -Path (Join-Path $treeDir 'a\link') -Target $outside | Out-Null
    Remove-PccTree -Path $treeDir
    Assert ((-not (Test-Path $treeDir)) -and (Test-Path (Join-Path $outside 'precious.txt'))) 'Remove-PccTree 刪除整個資料夾但不碰 junction 的目標'

    Write-Host '== 危險位置判斷（整理、永久刪除、送資源回收筒） =='
    $docs = [Environment]::GetFolderPath('MyDocuments')
    $chromeCache = Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Default\Cache'
    Assert ($null -eq (Get-PccUnsafeReason $chromeCache 'Delete')) '可以清 AppData 底下某個程式的快取'
    Assert ($null -eq (Get-PccUnsafeReason $env:TEMP 'Delete')) '可以清 Temp'
    Assert ($null -eq (Get-PccUnsafeReason (Join-Path $env:SystemRoot 'Temp') 'Delete')) '可以清 Windows\Temp'
    Assert ([bool](Get-PccUnsafeReason (Join-Path $env:SystemRoot 'System32') 'Delete')) '不能清 Windows 的其他資料夾'
    Assert ([bool](Get-PccUnsafeReason $env:LOCALAPPDATA 'Delete')) '不能清整個 AppData\Local'
    Assert ([bool](Get-PccUnsafeReason (Join-Path $env:USERPROFILE 'AppData') 'Recycle')) '送資源回收筒也不能整個 AppData'
    Assert ([bool](Get-PccUnsafeReason (Join-Path $env:USERPROFILE 'PCCleanup\x') 'Delete')) '不能清工作階段紀錄資料夾'
    Assert ([bool](Get-PccUnsafeReason $env:ProgramFiles 'Recycle')) '不能清 Program Files'
    if ($docs) {
        Assert ([bool](Get-PccUnsafeReason (Join-Path $docs 'old') 'Delete')) '不能永久刪除文件資料夾裡的檔案'
        Assert ($null -eq (Get-PccUnsafeReason (Join-Path $docs 'old') 'Recycle')) '文件資料夾可以送資源回收筒'
        Assert ($null -eq (Get-PccUnsafeReason $docs 'Organize')) '文件資料夾可以整理'
    }

    Write-Host '== 刪除腳本拒絕危險位置（只試跑，不加 -Apply） =='
    Assert ((Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', $env:USERPROFILE)) -match '拒絕清理') 'clean-old-files 拒絕使用者資料夾'
    Assert ((Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', ($env:SystemDrive + '\'))) -match '拒絕清理') 'clean-old-files 拒絕磁碟根目錄'
    Assert ((Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $env:LOCALAPPDATA)) -match '拒絕清理') 'clear-folder 拒絕整個 AppData\Local'
    Assert ((Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $env:ProgramFiles)) -match '拒絕清理') 'clear-folder 拒絕 Program Files'
    if ($docs -and (Test-Path -LiteralPath $docs)) {
        Assert ((Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', $docs)) -match '拒絕清理') 'clean-old-files 拒絕文件資料夾'
        Assert ((Run 'clean-old-files.ps1' @('-SessionDir', $session, '-Path', $docs, '-Recycle')) -notmatch '拒絕清理') 'clean-old-files -Recycle 可以試跑文件資料夾'
        $toDocs = Join-Path $work 'to-docs'
        New-Item -ItemType Junction -Path $toDocs -Target $docs | Out-Null
        try { Assert ((Run 'clear-folder.ps1' @('-SessionDir', $session, '-Path', $toDocs)) -match '拒絕清理') 'clear-folder 拒絕指向文件資料夾的 junction' }
        finally { [IO.Directory]::Delete($toDocs, $false) }  # 只刪連結本身，不碰目標
    } else { Write-Host '  SKIP  沒有文件資料夾' }

    Write-Host '== 檔案整理：計畫 → 執行（隔離）→ 還原 =='
    $dl = Join-Path $work 'Downloads'; New-Item -ItemType Directory -Path $dl | Out-Null
    'same' | Set-Content (Join-Path $dl 'report.pdf'); 'same' | Set-Content (Join-Path $dl 'report (1).pdf')
    'hw' | Set-Content (Join-Path $dl 'HW1_answer.pdf'); 'x' | Set-Content (Join-Path $dl 'random-file.pdf')
    'img' | Set-Content (Join-Path $dl 'photo.png'); 'secret' | Set-Content (Join-Path $dl 'openai-recovery-codes.txt')
    'exe' | Set-Content (Join-Path $dl 'tool-setup.exe'); 'vpn' | Set-Content (Join-Path $dl 'GlobalProtect64.msi')
    'zip' | Set-Content (Join-Path $dl 'project.zip'); New-Item -ItemType Directory -Path (Join-Path $dl 'project') | Out-Null
    'n' | Set-Content (Join-Path $dl 'project\readme.txt')
    $before = @(Get-ChildItem $dl -Recurse -Force | ForEach-Object { $_.FullName.Substring($dl.Length) } | Sort-Object)

    Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $dl, '-MinAgeMinutes', '0') | Out-Null
    $planFile = (Get-ChildItem $session -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName
    $plan = @(Import-Csv $planFile)
    $byName = @{}; foreach ($p in $plan) { $byName[(Split-Path $p.Source -Leaf)] = $p }
    Assert ($byName['report (1).pdf'].Action -eq 'Recycle') '重複檔保留較好的檔名、移除「(1)」'
    Assert ($byName['report.pdf'].Action -eq 'Move') '重複檔的保留者被搬移'
    Assert ($byName['HW1_answer.pdf'].Dest -like '*\文件\課業\*') '作業分到 文件\課業'
    Assert ($byName['random-file.pdf'].Dest -like '*\文件\未分類\*') '無法判斷的文件分到 未分類'
    Assert ($byName['openai-recovery-codes.txt'].Dest -like '*\個人證件與機密\*') '敏感檔集中'
    Assert ($byName['tool-setup.exe'].Action -eq 'Recycle') '一般安裝檔移除'
    Assert ($byName['GlobalProtect64.msi'].Action -eq 'Move') 'VPN 安裝檔保留'
    Assert ($byName['project.zip'].Action -eq 'Recycle') '已解壓縮的壓縮檔移除'
    Assert ($byName['project'].Dest -like '*\資料夾\project') '子資料夾集中'
    Assert (@(Get-ChildItem $dl -Force).Count -eq 10) '產生計畫時沒有搬動任何檔案'

    $q = Join-Path $work 'quarantine'
    Run 'organize-apply.ps1' @('-SessionDir', $session, '-Plan', $planFile, '-QuarantineDir', $q) | Out-Null
    Assert (Test-Path (Join-Path $dl 'photo.png')) 'organize-apply 未加 -Apply 時不搬移'
    Run 'organize-apply.ps1' @('-SessionDir', $session, '-Plan', $planFile, '-QuarantineDir', $q, '-Apply') | Out-Null
    Assert (Test-Path (Join-Path $dl '圖片\photo.png')) '圖片已搬移'
    Assert (Test-Path (Join-Path $q 'tool-setup.exe')) '移除項目進入隔離資料夾'
    Assert (Test-Path (Join-Path $dl '_整理紀錄\organize-undo.ps1')) '整理目標底下留有還原腳本'
    $logFile = (Get-ChildItem (Join-Path $dl '_整理紀錄') -Filter 'organize-log-*.csv' | Select-Object -First 1).FullName
    Assert (@(Import-Csv $logFile | Where-Object Status -ne 'OK').Count -eq 0) '所有項目都成功'

    & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dl '_整理紀錄\organize-undo.ps1') -Log $logFile -Apply | Out-Null
    Remove-Item -LiteralPath (Join-Path $dl '_整理紀錄') -Recurse -Force
    Get-ChildItem $dl -Directory | Where-Object { -not (Get-ChildItem $_.FullName -Recurse -File) } | Remove-Item -Recurse -Force
    $after = @(Get-ChildItem $dl -Recurse -Force | ForEach-Object { $_.FullName.Substring($dl.Length) } | Sort-Object)
    Assert ((Compare-Object $before $after).Count -eq 0) "還原後結構與原本相同（差異：$((Compare-Object $before $after | ForEach-Object { $_.InputObject }) -join ', ')）"

    Write-Host '== 資源回收筒放不下時不刪除 =='
    $binFile = Join-Path $work 'bin-test.txt'; 'x' | Set-Content $binFile
    Assert ($null -eq (Get-PccRecycleBinBlocker -Path $binFile -Bytes 10)) '本機小檔案可以進資源回收筒'
    Assert ([bool](Get-PccRecycleBinBlocker -Path '\\server\share\a.txt' -Bytes 10)) '網路路徑判定為無法進資源回收筒'
    Assert ([bool](Get-PccRecycleBinBlocker -Path $binFile -Bytes (1024L * 1TB))) '超過上限判定為無法進資源回收筒'
    $threw = $false; try { Remove-PccToRecycleBin -Path $binFile -Bytes (1024L * 1TB) } catch { $threw = $true }
    Assert ($threw -and (Test-Path $binFile)) '放不下時丟出例外並保留原檔'

    Write-Host '== 整理計畫拒絕危險的根目錄 =='
    $planCount = @(Get-ChildItem $session -Filter 'organize-plan-*.csv').Count
    $o1 = Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $env:USERPROFILE)
    $o2 = Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', ($env:SystemDrive + '\'))
    Assert ($o1 -match '不建議整理') '拒絕使用者資料夾本身'
    Assert ($o2 -match '不建議整理') '拒絕磁碟根目錄'
    $appDataRoot = Join-Path $env:USERPROFILE 'AppData'
    Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $appDataRoot)) -match '不建議整理') '拒絕 AppData 本身'
    $lowDir = Join-Path $appDataRoot 'LocalLow'
    if (Test-Path $lowDir) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $lowDir)) -match '不建議整理') '拒絕 AppData\LocalLow' }
    Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $env:TEMP)) -match '不建議整理') '拒絕 Temp 本身（只允許 Temp 底下的子資料夾）'
    if (Test-Path -LiteralPath ($env:SystemDrive + '\PROGRA~1')) {
        Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', ($env:SystemDrive + '\PROGRA~1'))) -match '不建議整理') '拒絕 8.3 短檔名的 Program Files'
        Assert ((Get-PccFinalPath ($env:SystemDrive + '\PROGRA~1')) -eq $env:ProgramFiles) 'Get-PccFinalPath 展開 8.3 短檔名'
    } else { Write-Host '  SKIP  系統磁碟沒有 8.3 短檔名，略過 PROGRA~1 測試' }
    # Windows 內建的相容性連結：路徑中間或最後一層是 junction／symlink
    $das = Join-Path ($env:SystemDrive + '\Documents and Settings') (Join-Path $env:USERNAME 'AppData')
    if (Get-PccFinalPath $das) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $das)) -match '不建議整理') '拒絕經由 Documents and Settings 的 AppData' }
    else { Write-Host '  SKIP  沒有 Documents and Settings 相容性連結' }
    $allUsers = Join-Path (Split-Path $env:USERPROFILE -Parent) 'All Users'
    if (Get-PccFinalPath $allUsers) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $allUsers)) -match '不建議整理') '拒絕 All Users（實際是 ProgramData）' }
    else { Write-Host '  SKIP  沒有 All Users 相容性連結' }
    $defAppData = Join-Path (Split-Path $env:USERPROFILE -Parent) 'Default\AppData'
    if (Test-Path -LiteralPath $defAppData) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $defAppData)) -match '不建議整理') '拒絕預設使用者設定檔' }
    $adminShare = '\\localhost\' + $env:SystemDrive.TrimEnd(':') + '$\Users\' + $env:USERNAME + '\AppData'
    if (Get-PccFinalPath $adminShare) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $adminShare)) -match '不建議整理') '拒絕經由本機系統管理共用的 AppData' }
    else { Write-Host '  SKIP  無法存取本機系統管理共用' }
    Assert ((Get-PccFinalPath (Join-Path $scan 'link')) -eq $real) 'Get-PccFinalPath 解析 junction'
    Assert ($null -eq (Get-PccFinalPath (Join-Path $work 'no-such-dir'))) 'Get-PccFinalPath 解析失敗時回傳 null'
    $toProfile = Join-Path $work 'to-profile'
    New-Item -ItemType Junction -Path $toProfile -Target $env:USERPROFILE | Out-Null
    try { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $toProfile)) -match '不建議整理') '拒絕指向使用者資料夾的 junction' }
    finally { [IO.Directory]::Delete($toProfile, $false) }  # 只刪連結本身，不碰目標
    Assert ((Test-Path $env:USERPROFILE) -and -not (Test-Path $toProfile)) '測試用 junction 已移除，目標完好'
    Assert (@(Get-ChildItem $session -Filter 'organize-plan-*.csv').Count -eq $planCount) '被拒絕時沒有產生計畫'
    Assert ($byName['report (1).pdf'].Keep -like '*\report.pdf') '重複檔的計畫記下保留的那份'
    Assert ($byName['openai-recovery-codes.txt'] -and ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $dl, '-MinAgeMinutes', '0')) -notmatch 'openai-recovery')) '輸出不印出敏感檔名'

    Write-Host '== 整理計畫略過下載中與剛修改的項目 =='
    $busy = Join-Path $work 'busy'; New-Item -ItemType Directory -Path $busy | Out-Null
    foreach ($n in 'movie.mp4.crdownload', 'big.iso.part', 'fresh.pdf', 'old.pdf') { 'x' | Set-Content (Join-Path $busy $n) }
    New-Item -ItemType Directory -Path (Join-Path $busy 'fresh-folder'), (Join-Path $busy 'old-folder') | Out-Null
    foreach ($n in 'movie.mp4.crdownload', 'big.iso.part', 'old.pdf', 'old-folder') { (Get-Item -LiteralPath (Join-Path $busy $n)).LastWriteTime = (Get-Date).AddDays(-1) }
    $busySession = Join-Path $work 'busy-session'
    $busyOut = Run 'organize-plan.ps1' @('-SessionDir', $busySession, '-Root', $busy)
    $busyPlan = @(Import-Csv (Get-ChildItem $busySession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName | ForEach-Object { Split-Path $_.Source -Leaf })
    Assert ($busyPlan.Count -eq 2 -and $busyPlan -contains 'old.pdf' -and $busyPlan -contains 'old-folder') "只列入舊檔與舊資料夾（計畫：$($busyPlan -join ', ')）"
    Assert ($busyOut -match '略過 4 個') '輸出說明略過了幾個項目'
    $busySession0 = Join-Path $work 'busy-session0'
    Run 'organize-plan.ps1' @('-SessionDir', $busySession0, '-Root', $busy, '-MinAgeMinutes', '0') | Out-Null
    $busyPlan0 = @(Import-Csv (Get-ChildItem $busySession0 -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName | ForEach-Object { Split-Path $_.Source -Leaf })
    Assert ($busyPlan0 -contains 'fresh.pdf' -and $busyPlan0 -notcontains 'big.iso.part' -and $busyPlan0 -notcontains 'movie.mp4.crdownload') '-MinAgeMinutes 0 不看修改時間，但下載中的副檔名仍略過'

    Write-Host '== 重複檔：保留的那份被改動時略過 =='
    $dup = Join-Path $work 'dup'; New-Item -ItemType Directory -Path $dup | Out-Null
    'same' | Set-Content (Join-Path $dup 'a.txt'); 'same' | Set-Content (Join-Path $dup 'a (1).txt')
    $dupSession = Join-Path $work 'dup-session'
    Run 'organize-plan.ps1' @('-SessionDir', $dupSession, '-Root', $dup, '-MinAgeMinutes', '0') | Out-Null
    $dupPlan = (Get-ChildItem $dupSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName
    'changed' | Set-Content (Join-Path $dup 'a.txt')
    Run 'organize-apply.ps1' @('-SessionDir', $dupSession, '-Plan', $dupPlan, '-QuarantineDir', (Join-Path $work 'dup-q'), '-Apply') | Out-Null
    $dupLog = Import-Csv (Get-ChildItem $dupSession -Filter 'organize-log-*.csv' | Select-Object -First 1).FullName
    Assert (($dupLog | Where-Object { $_.Source -like '*a (1).txt' }).Status -like 'SKIPPED*') '內容已不同時略過，不移除'
    Assert (Test-Path (Join-Path $dup 'a (1).txt')) '被略過的重複檔仍在原位'

    Write-Host '== 還原失敗會被計入 =='
    $u = Join-Path $work 'undo'; New-Item -ItemType Directory -Path $u | Out-Null
    $moved = Join-Path $u 'moved.txt'; 'm' | Set-Content $moved
    $undoLog = Join-Path $u 'log.csv'
    @([pscustomobject]@{ Source = (Join-Path $u 'orig.txt'); Action = 'Move'; Final = $moved; Status = 'OK'; Reason = '' }) | Export-Csv -LiteralPath $undoLog -NoTypeInformation -Encoding UTF8
    $lock = [IO.File]::Open($moved, 'Open', 'Read', 'None')
    try { $uo = Run 'organize-undo.ps1' @('-Log', $undoLog, '-Apply'); $uCode = $LASTEXITCODE } finally { $lock.Close() }
    Assert ($uo -match '失敗 1 筆' -and $uo -match '已還原 0 筆') "搬移失敗時不算成功（輸出：$($uo.Trim() -replace '\s+', ' ')）"
    Assert ($uCode -eq 1) '還原失敗時結束代碼為 1'
    Remove-Item -LiteralPath $moved -Force
    $uo2 = Run 'organize-undo.ps1' @('-Log', $undoLog, '-Apply'); $uCode2 = $LASTEXITCODE
    Assert ($uo2 -match '略過 1 筆' -and $uCode2 -eq 1) '找不到要還原的檔案時結束代碼也是 1'

    Write-Host '== 掃描腳本維持唯讀 =='
    $readOnly = 'scan-overview.ps1', 'scan-cleanup-targets.ps1', 'scan-large-items.ps1', 'scan-system-items.ps1', 'scan-installed-apps.ps1', 'scan-startup.ps1', 'health-check.ps1', 'scan-git-projects.ps1', 'scan-app-data.ps1'
    $danger = '\b(Remove-Item|Move-Item|Rename-Item|Clear-Content|Clear-RecycleBin|Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Set-Service|Stop-Service|Stop-Process|Disable-ScheduledTask|Set-ScheduledTask|Uninstall-Package|Delete-DeliveryOptimizationCache)\b|powercfg\s+/(h|change|setactive|delete)|fsutil\s+behavior\s+set|vssadmin\s+delete|StartComponentCleanup\s*$|\.Delete\(|\bmsiexec\b'
    foreach ($n in $readOnly) {
        $code = @(Get-Content -LiteralPath (Join-Path $scripts $n) -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*#' } | ForEach-Object { $_ -replace "'[^']*'", "''" -replace '"[^"]*"', '""' })
        $hits = @($code | Where-Object { $_ -match $danger })
        Assert ($hits.Count -eq 0) "$n 沒有刪除、搬移或改設定的指令（$($hits -join ' | ')）"
    }

    Write-Host '== 快速走訪器（單次走訪：大小、大型檔案、子資料夾拆分、舊檔） =='
    $wroot = Join-Path $work 'walk'
    New-Item -ItemType Directory -Path (Join-Path $wroot 'a\deep'), (Join-Path $wroot 'b'), (Join-Path $wroot 'skipme') | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $wroot 'a\deep\big.bin'), (New-Object byte[] (2MB)))
    [IO.File]::WriteAllBytes((Join-Path $wroot 'a\small.txt'), (New-Object byte[] 300))
    [IO.File]::WriteAllBytes((Join-Path $wroot 'b\old.txt'), (New-Object byte[] 700))
    [IO.File]::WriteAllBytes((Join-Path $wroot 'loose.txt'), (New-Object byte[] 50))
    [IO.File]::WriteAllBytes((Join-Path $wroot 'skipme\x.bin'), (New-Object byte[] 999))
    (Get-Item (Join-Path $wroot 'b\old.txt')).LastWriteTime = (Get-Date).AddDays(-30)
    New-Item -ItemType Junction -Path (Join-Path $wroot 'link') -Target $real | Out-Null
    try {
        $w1 = Invoke-PccWalk -Root $wroot -MinBigBytes 1MB -Breakdown @($wroot) -Skip @(Join-Path $wroot 'skipme') -Threads 1 -OlderThan (Get-Date).AddDays(-7)
        $w8 = Invoke-PccWalk -Root $wroot -MinBigBytes 1MB -Breakdown @($wroot) -Skip @(Join-Path $wroot 'skipme') -Threads 8
        $expect = 2MB + 300 + 700 + 50
        Assert ($w1.Bytes -eq $expect -and $w8.Bytes -eq $expect) "單執行緒與多執行緒結果相同（$($w1.Bytes)／$($w8.Bytes)，預期 $expect）"
        Assert ($w1.SkippedLinks -eq 1) '不跟隨 junction'
        Assert ($w1.BigFiles.Count -eq 1 -and $w1.BigFiles[0].Path -like '*\a\deep\big.bin') '大型檔案只收集超過門檻的檔案'
        Assert ($w1.OldBytes -eq 700 -and $w1.OldFiles -eq 1) '舊檔統計正確'
        $bk = @{}; foreach ($b in $w8.Buckets) { $bk[(Split-Path $b.Path -Leaf) + $(if ($b.LooseFiles) { '*' } else { '' })] = $b.Bytes }
        Assert ($bk['a'] -eq (2MB + 300) -and $bk['b'] -eq 700) "子資料夾大小含所有下層（a=$($bk['a'])、b=$($bk['b'])）"
        Assert ($bk.ContainsKey('walk*') -and $bk['walk*'] -eq 50) '直接放在上層的檔案另外合計'
        Assert (-not $bk.ContainsKey('skipme') -and -not $bk.ContainsKey('link')) '略過清單與 junction 不出現在拆分中'
        $ds = Get-PccDirStats (Join-Path $wroot 'a')
        Assert ((Invoke-PccWalk -Root (Join-Path $wroot 'a')).Bytes -eq $ds.Bytes) '與 Get-PccDirStats 的大小一致'
        $miss = Invoke-PccWalk -Root (Join-Path $work 'no-such-dir')
        Assert ($miss.Bytes -eq 0 -and $miss.Dirs -eq 0) '不存在的資料夾回傳 0 而不是錯誤'

        # NTFS 允許超出 .NET DateTime 範圍的修改時間；走訪器不能因此讓整個程序崩潰
        if (-not ('PccTest.FileTime' -as [type])) {
            Add-Type -Namespace PccTest -Name FileTime -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetFileTime(Microsoft.Win32.SafeHandles.SafeFileHandle h, IntPtr created, IntPtr accessed, ref long written);'
        }
        $oddRoot = Join-Path $work 'odd-time'; New-Item -ItemType Directory -Path (Join-Path $oddRoot 'sub') | Out-Null
        $oddFile = Join-Path $oddRoot 'sub\future.bin'
        [IO.File]::WriteAllBytes($oddFile, (New-Object byte[] (2MB)))
        $fs = [IO.File]::Open($oddFile, 'Open', 'Write')
        try { $ft = 0x7FFF000000000000; $setOk = [PccTest.FileTime]::SetFileTime($fs.SafeFileHandle, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$ft) } finally { $fs.Dispose() }
        Assert $setOk '測試檔已設成超出範圍的修改時間'
        $o1 = Invoke-PccWalk -Root $oddRoot -MinBigBytes 1MB -Threads 1
        $o8 = Invoke-PccWalk -Root $oddRoot -MinBigBytes 1MB -Breakdown @($oddRoot) -Threads 8 -OlderThan (Get-Date)
        Assert ($o1.Bytes -eq 2MB -and $o8.Bytes -eq 2MB -and $o8.BigFiles.Count -eq 1 -and $o8.BigFiles[0].LastWrite -eq [datetime]::MinValue) '超出範圍的修改時間不會中斷走訪（時間記為未知）'
        $oddSession = Join-Path $work 'odd-session'
        Run 'scan-large-items.ps1' @('-SessionDir', $oddSession, '-Roots', $oddRoot, '-MinSizeMB', '1', '-ExcludePattern', 'pcc-no-match') | Out-Null
        $oddCode = $LASTEXITCODE
        $odd = Read-PccJson (Join-Path $oddSession 'large-items.json')
        Assert ($oddCode -eq 0 -and $null -ne $odd -and @($odd.largeFiles).Count -eq 1 -and $odd.largeFiles[0].LastWrite -eq '') "scan-large-items 遇到超出範圍的修改時間仍正常產生結果（結束代碼 $oddCode）"

        Write-Host '== scan-large-items（指定根目錄） =='
        $lsSession = Join-Path $work 'ls-session'
        # 測試資料夾在 %TEMP% 底下，預設會被大型檔案清單排除，所以這裡換成不會命中的規則
        $lsOut = Run 'scan-large-items.ps1' @('-SessionDir', $lsSession, '-Roots', $wroot, '-MinSizeMB', '1', '-ExcludePattern', 'pcc-no-match')
        $ls = Read-PccJson (Join-Path $lsSession 'large-items.json')
        Assert ($null -ne $ls) "產生 large-items.json（輸出：$($lsOut.Trim() -replace '\s+', ' ')）"
        Assert (@($ls.largeFiles).Count -eq 1 -and -not $ls.largeFiles[0].SystemFile) '大型檔案清單正確且未誤標為系統檔'
        $lsSession2 = Join-Path $work 'ls-session2'
        Run 'scan-large-items.ps1' @('-SessionDir', $lsSession2, '-Roots', $wroot, '-MinSizeMB', '1') | Out-Null
        $ls2 = Read-PccJson (Join-Path $lsSession2 'large-items.json')
        Assert ($null -ne $ls2 -and @($ls2.largeFiles).Count -eq 0 -and $ls2.rootTotals[0].Bytes -eq $ls.rootTotals[0].Bytes) '預設排除 Temp 內的大型檔案，但資料夾大小照算'
        $rf = @{}; foreach ($f in $ls.rootFolders) { $rf[(Split-Path $f.Path -Leaf)] = $f.Bytes }
        Assert ($rf['a'] -eq (2MB + 300) -and $rf['skipme'] -eq 999) "根目錄資料夾大小（a=$($rf['a'])）"
        Assert ($ls.rootTotals[0].SkippedLinks -eq 1 -and $null -ne $ls.durationSeconds) '記錄略過的連結數與耗時'
    } finally { [IO.Directory]::Delete((Join-Path $wroot 'link'), $false) }
    Assert (Test-Path (Join-Path $real 'big.bin')) '測試用 junction 已移除，目標完好'

    Write-Host '== scan-system-items（一般權限不會失敗） =='
    $sysSession = Join-Path $work 'sys-session'
    $sysOut = Run 'scan-system-items.ps1' @('-SessionDir', $sysSession, '-SkipComponentStore', '-Lang', 'en')
    $sys = Read-PccJson (Join-Path $sysSession 'system-items.json')
    Assert ($null -ne $sys -and @($sys.items).Count -ge 10) "產生 system-items.json（$(@($sys.items).Count) 項）"
    Assert (@($sys.items | Where-Object Risk -ne 'C').Count -eq 0) '系統層項目全部是 C 類'
    Assert (@($sys.items | Where-Object { -not $_.Method }).Count -eq 0) '每一項都有官方清理方式'
    Assert (@($sys.items | Where-Object { $_.Status -eq 'needs-admin' -and -not $_.AdminSteps }).Count -eq 0) '需要管理員的項目都附操作步驟'
    if (-not (Test-PccIsAdmin)) { Assert (@($sys.needsAdmin) -contains 'winsxs' -and @($sys.needsAdmin) -contains 'shadow-storage') '非管理員時 WinSxS 與還原點標成需要管理員' }
    Assert ($sysOut -notmatch '[\u4e00-\u9fff]') '英文輸出沒有中文'
    $co = @($sys.items | Where-Object Id -eq 'compact-os')
    Assert ($co.Count -eq 1 -and $co[0].Method -match 'CompactOS' -and $co[0].Extra.state) "Compact OS 項目附上目前狀態與官方指令（$($co[0].Extra.state)）"

    Write-Host '== scan-installed-apps =='
    $appSession = Join-Path $work 'app-session'
    Run 'scan-installed-apps.ps1' @('-SessionDir', $appSession, '-SkipFolderSize') | Out-Null
    $ia = Read-PccJson (Join-Path $appSession 'installed-apps.json')
    Assert ($null -ne $ia -and $ia.count -eq @($ia.apps).Count) "產生 installed-apps.json（$($ia.count) 個程式）"
    Assert (@($ia.apps | Where-Object { -not $_.Name -or $_.HasUninstallString -isnot [bool] }).Count -eq 0) '每個程式都有名稱與 HasUninstallString'
    Assert (@($ia.apps | Where-Object { $_.LastUsed -and $_.LastUsed.source -notin 'UserAssist', 'Prefetch' }).Count -eq 0) '最後使用都標出來源'
    Assert ($ia.lastUsedSources.prefetch.status -in 'ok', 'needs-admin', 'unavailable') 'Prefetch 狀態有說明'

    Write-Host '== scan-cleanup-targets：自動清理只限 A 類 =='
    $ctSession = Join-Path $work 'ct-session'
    Run 'scan-cleanup-targets.ps1' @('-SessionDir', $ctSession, '-SkipToolQueries') | Out-Null
    $ct = Read-PccJson (Join-Path $ctSession 'cleanup-targets.json')
    Assert ($null -ne $ct) '產生 cleanup-targets.json'
    Assert (@($ct.targets | Where-Object { $_.Action -ne 'manual' -and $_.Risk -ne 'A' }).Count -eq 0) '只有 A 類項目可以自動清理'
    Assert (@($ct.targets | Where-Object { $_.Risk -notin 'A', 'B' }).Count -eq 0) '快取清單沒有 C 類項目（系統層項目在 scan-system-items）'
    Assert (@($ct.targets | Group-Object Id | Where-Object Count -gt 1).Count -eq 0) 'Id 不重複'
    Assert (@($ct.targets | Where-Object { $_.Id -like 'spotify*' -or $_.Id -like 'zoom-data' -or $_.Id -like 'maven*' } | Where-Object Action -ne 'manual').Count -eq 0) '可能含使用者資料的項目只能手動處理'

    Write-Host '== git 專案與 worktree 掃描（不連網） =='
    if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
        $gitEnv = @{ GIT_AUTHOR_NAME = 'PCC Test'; GIT_AUTHOR_EMAIL = 'pcc@example.invalid'; GIT_COMMITTER_NAME = 'PCC Test'; GIT_COMMITTER_EMAIL = 'pcc@example.invalid' }
        foreach ($k in $gitEnv.Keys) { Set-Item "env:$k" $gitEnv[$k] }
        $gRoot = Join-Path $work 'gitroot'; $gRemotes = Join-Path $work 'gitremotes'
        New-Item -ItemType Directory -Path $gRoot, $gRemotes | Out-Null
        # 用實際的長路徑（不是 RUNNER~1 這種短檔名），git 記錄的路徑才會一致
        $gRoot = Get-PccResolved $gRoot; $gRemotes = Get-PccResolved $gRemotes
        function New-TestRepo([string]$Name, [switch]$NoRemote, [hashtable]$Files = @{ 'README.md' = 'hi' }, [string]$Root = $gRoot) {
            $d = Join-Path $Root $Name; New-Item -ItemType Directory -Path $d | Out-Null
            G -C $d -c init.defaultBranch=main init -q | Out-Null
            foreach ($k in $Files.Keys) { [IO.File]::WriteAllText((Join-Path $d $k), $Files[$k]) }
            G -C $d add -A | Out-Null; G -C $d commit -q -m init | Out-Null
            if (-not $NoRemote) {
                $bare = Join-Path $gRemotes "$Name.git"
                G -c init.defaultBranch=main init -q --bare $bare | Out-Null
                G -C $d remote add origin $bare | Out-Null
                G -C $d push -q -u origin main | Out-Null
            }
            $d
        }
        $gClean = New-TestRepo 'clean'
        $gDirty = New-TestRepo 'dirty'; [IO.File]::WriteAllText((Join-Path $gDirty 'README.md'), 'changed')
        $gUntr = New-TestRepo 'untracked'; [IO.File]::WriteAllText((Join-Path $gUntr 'new.txt'), 'x')
        $gStash = New-TestRepo 'stashed'; [IO.File]::WriteAllText((Join-Path $gStash 'README.md'), 'wip'); G -C $gStash stash -q | Out-Null
        $gUnp = New-TestRepo 'unpushed'; [IO.File]::WriteAllText((Join-Path $gUnp 'b.txt'), 'b'); G -C $gUnp add -A | Out-Null; G -C $gUnp commit -q -m more | Out-Null
        $gNoRemote = New-TestRepo 'noremote' -NoRemote
        $gBad = New-TestRepo 'badremote' -NoRemote; G -C $gBad remote add origin (Join-Path $gRemotes 'does-not-exist.git') | Out-Null
        $gArt = New-TestRepo 'artifacts' -Files @{ 'package.json' = '{}'; '.gitignore' = "node_modules/`n.env`n" }
        New-Item -ItemType Directory -Path (Join-Path $gArt 'node_modules\left-pad') -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $gArt 'node_modules\left-pad\index.js'), (New-Object byte[] 2048))
        [IO.File]::WriteAllText((Join-Path $gArt '.env'), 'SECRET=1')
        $gNm = New-TestRepo 'nm-not-ignored' -Files @{ 'package.json' = '{}' }
        New-Item -ItemType Directory -Path (Join-Path $gNm 'node_modules') | Out-Null
        [IO.File]::WriteAllText((Join-Path $gNm 'node_modules\a.js'), 'x')
        $gWt = New-TestRepo 'wtrepo'
        $gFeat = Join-Path $gRoot 'wtrepo-feat'; $gWtDirty = Join-Path $gRoot 'wtrepo-dirty'; $gGone = Join-Path $gRoot 'wtrepo-gone'
        G -C $gWt worktree add -q -b feat $gFeat | Out-Null
        G -C $gWt worktree add -q -b dirtywt $gWtDirty | Out-Null
        [IO.File]::WriteAllText((Join-Path $gWtDirty 'README.md'), 'changed')
        G -C $gWt worktree add -q -b gone $gGone | Out-Null
        Remove-PccTree -Path $gGone

        $gpSession = Join-Path $work 'gp-session'
        # -RecentDays 0：剛建立的測試專案不會因為「最近才改過」而被建議保留
        $gpOut = Run 'scan-git-projects.ps1' @('-SessionDir', $gpSession, '-Roots', $gRoot, '-RecentDays', '0', '-MinArtifactMB', '0')
        $gp = Read-PccJson (Join-Path $gpSession 'git-projects.json')
        Assert ($null -ne $gp -and $gp.gitFound) "產生 git-projects.json（輸出：$($gpOut.Trim() -replace '\s+', ' ')）"
        $wtBy = @{}; $repoBy = @{}
        foreach ($r in @($gp.repos)) { $repoBy[(Split-Path $r.MainPath -Leaf)] = $r; foreach ($w in @($r.Worktrees)) { $wtBy[(Split-Path $w.Path -Leaf)] = $w } }
        function Why([string]$n) { if ($wtBy.ContainsKey($n)) { "$($wtBy[$n].Verdict)：$(@($wtBy[$n].Reasons) -join ', ')" } else { '沒有找到' } }
        function HasReason([string]$n, [string]$why) { $wtBy.ContainsKey($n) -and (@($wtBy[$n].Reasons) -contains $why) }
        Assert ($gp.summary.repos -eq 10 -and $gp.summary.worktrees -eq 13) "找到 10 個專案、13 個資料夾（$($gp.summary.repos)、$($gp.summary.worktrees)）"
        Assert ($repoBy['clean'].RemoteStatus -eq 'recorded' -and $repoBy['clean'].LastFetch -and $repoBy['clean'].DefaultBranch -eq 'origin/main') "依本機的遠端追蹤分支判斷並找到預設分支（$($repoBy['clean'].RemoteStatus)、$($repoBy['clean'].LastFetch)、$($repoBy['clean'].DefaultBranch)）"
        Assert ($wtBy['clean'].Verdict -eq 'removable' -and $wtBy['clean'].Tier -eq 'B') "乾淨且已推送的專案標為可移除（$(Why 'clean')）"
        Assert ((HasReason 'dirty' 'modified') -and $wtBy['dirty'].Verdict -eq 'keep') "有未提交的修改要保留（$(Why 'dirty')）"
        Assert (HasReason 'untracked' 'untracked') "有未追蹤的檔案要保留（$(Why 'untracked')）"
        Assert (HasReason 'stashed' 'stash') "有 stash 要保留（$(Why 'stashed')）"
        Assert ((HasReason 'unpushed' 'unpushed') -and $repoBy['unpushed'].UnpushedTotal -eq 1) "有未推送的提交要保留（$(Why 'unpushed')）"
        Assert (HasReason 'noremote' 'no-remote') "沒有遠端要保留（$(Why 'noremote')）"
        Assert ((HasReason 'badremote' 'no-upstream') -and $repoBy['badremote'].RemoteStatus -eq 'none' -and $wtBy['badremote'].Verdict -eq 'keep') "有遠端但從沒 fetch 或 push 過時保留並標示（$(Why 'badremote')）"
        $artW = $wtBy['artifacts']
        Assert ($artW.Verdict -eq 'keep-artifacts-ok' -and (HasReason 'artifacts' 'ignored-local') -and @($artW.IgnoredLocal) -contains '.env') "被忽略的 .env 讓專案保留（$(Why 'artifacts')）"
        Assert (@($artW.Artifacts).Count -eq 1 -and $artW.Artifacts[0].Kind -eq 'Node.js' -and (Split-Path $artW.Artifacts[0].Path -Leaf) -eq 'node_modules') '被忽略且有 package.json 的 node_modules 列為專案產物'
        Assert (@($wtBy['nm-not-ignored'].Artifacts).Count -eq 0 -and (HasReason 'nm-not-ignored' 'untracked')) "沒被忽略的 node_modules 不算產物（$(Why 'nm-not-ignored')）"
        Assert (HasReason 'wtrepo' 'linked-worktrees') "有其他 worktree 的主資料夾要保留（$(Why 'wtrepo')）"
        Assert ($wtBy['wtrepo-feat'].Verdict -eq 'removable' -and -not $wtBy['wtrepo-feat'].IsMain) "乾淨的 worktree 可移除（$(Why 'wtrepo-feat')）"
        Assert (HasReason 'wtrepo-dirty' 'modified') "有修改的 worktree 要保留（$(Why 'wtrepo-dirty')）"
        Assert ($wtBy['wtrepo-gone'].Verdict -eq 'prune' -and $wtBy['wtrepo-gone'].Tier -eq 'A') "資料夾不在的 worktree 只清除紀錄（$(Why 'wtrepo-gone')）"
        Assert (@($wtBy.Values | Where-Object { -not $_.ReasonText -and $_.Reasons }).Count -eq 0 -and @($wtBy.Values | Where-Object { @($_.Reasons).Count -ne @($_.ReasonText).Count }).Count -eq 0) '每個原因都有文字說明'
        Write-Host '== 掃描不連網：依本機的遠端追蹤分支判斷 =='
        $gRoot3 = Join-Path $work 'gitroot3'; New-Item -ItemType Directory -Path $gRoot3 | Out-Null; $gRoot3 = Get-PccResolved $gRoot3
        $rtOk = New-TestRepo 'pushed' -Root $gRoot3
        $rtAhead = New-TestRepo 'ahead' -Root $gRoot3; [IO.File]::WriteAllText((Join-Path $rtAhead 'c.txt'), 'c'); G -C $rtAhead add -A | Out-Null; G -C $rtAhead commit -q -m more | Out-Null
        $rtNoUp = New-TestRepo 'noupstream' -Root $gRoot3; G -C $rtNoUp branch -q side | Out-Null
        $rtGone = New-TestRepo 'gone' -Root $gRoot3; G -C $rtGone update-ref -d refs/remotes/origin/main | Out-Null
        $rtStale = New-TestRepo 'stale' -Root $gRoot3
        (Get-Item -LiteralPath (Join-Path $rtStale '.git\logs\refs\remotes\origin\main') -Force).LastWriteTime = (Get-Date).AddDays(-60)
        # 會留下標記的遠端：remote helper（remote.evil.vcs）、本機路徑遠端的 uploadpack、長得像選項的遠端名稱，以及連不到的網址
        $rtNet = New-TestRepo 'netrepo' -Root $gRoot3
        $mkVcs = Join-Path $work 'marker-vcs.txt'; $mkUp2 = Join-Path $work 'marker-uploadpack2.txt'; $mkName = Join-Path $work 'marker-remotename.txt'
        $gitBin = Join-Path $work 'fakegitbin'; New-Item -ItemType Directory -Path $gitBin | Out-Null
        [IO.File]::WriteAllText((Join-Path $gitBin 'git-remote-pccmark'), "#!/bin/sh`necho ran > '$($mkVcs -replace '\\', '/')'`nexit 1`n")
        G -C $rtNet config remote.origin.uploadpack "echo ran > '$($mkUp2 -replace '\\', '/')'; git-upload-pack" | Out-Null
        G -C $rtNet config remote.evil.vcs pccmark | Out-Null; G -C $rtNet config remote.evil.url x | Out-Null
        G -C $rtNet config remote.web.url 'https://example.invalid/none.git' | Out-Null
        [IO.File]::AppendAllText((Join-Path $rtNet '.git\config'), "[remote ""--upload-pack=echo ran > '$($mkName -replace '\\', '/')'; git-upload-pack""]`n`turl = ../none`n")
        # 第 4 輪：只在本機 tag／自訂 ref 上的提交、指回自己的遠端、沒合併的分支、FETCH_HEAD 只算給對應的遠端
        $rtTag = New-TestRepo 'tagonly' -Root $gRoot3; [IO.File]::WriteAllText((Join-Path $rtTag 't.txt'), 't'); G -C $rtTag add -A | Out-Null; G -C $rtTag commit -q -m t | Out-Null
        G -C $rtTag tag -a v-local -m x | Out-Null; G -C $rtTag reset -q --hard HEAD~1 | Out-Null
        $rtKeep = New-TestRepo 'keepref' -Root $gRoot3; [IO.File]::WriteAllText((Join-Path $rtKeep 't.txt'), 't'); G -C $rtKeep add -A | Out-Null; G -C $rtKeep commit -q -m t | Out-Null
        G -C $rtKeep update-ref refs/keep/mywork HEAD | Out-Null; G -C $rtKeep reset -q --hard HEAD~1 | Out-Null
        $rtStash = New-TestRepo 'stashonly' -Root $gRoot3; [IO.File]::WriteAllText((Join-Path $rtStash 'README.md'), 'wip'); G -C $rtStash stash -q | Out-Null
        $rtSelf = New-TestRepo 'selfremote' -Root $gRoot3; G -C $rtSelf remote add self . | Out-Null
        [IO.File]::WriteAllText((Join-Path $rtSelf 's.txt'), 's'); G -C $rtSelf add -A | Out-Null; G -C $rtSelf commit -q -m s | Out-Null
        G -C $rtSelf update-ref refs/remotes/self/main HEAD | Out-Null; G -C $rtSelf branch -q -u self/main main | Out-Null
        $rtUnm = New-TestRepo 'unmerged' -Root $gRoot3; G -C $rtUnm checkout -q -b feature | Out-Null
        [IO.File]::WriteAllText((Join-Path $rtUnm 'f.txt'), 'f'); G -C $rtUnm add -A | Out-Null; G -C $rtUnm commit -q -m f | Out-Null
        G -C $rtUnm push -q -u origin feature | Out-Null; G -C $rtUnm checkout -q main | Out-Null
        # FETCH_HEAD 記錄的是另一個遠端：origin 的紀錄仍然太舊
        $rtFh = New-TestRepo 'fhother' -Root $gRoot3
        (Get-Item -LiteralPath (Join-Path $rtFh '.git\logs\refs\remotes\origin\main') -Force).LastWriteTime = (Get-Date).AddDays(-60)
        G -C $rtFh remote add other 'https://example.invalid/other.git' | Out-Null
        $fhSha = (G -C $rtFh rev-parse HEAD | Out-String).Trim()
        [IO.File]::WriteAllText((Join-Path $rtFh '.git\FETCH_HEAD'), "$fhSha`t`tbranch 'main' of https://example.invalid/other`n")
        # linked worktree 自己的 FETCH_HEAD（.git\worktrees\<名稱>\FETCH_HEAD）記錄的是 origin：origin 的紀錄是新的
        $rtFw = New-TestRepo 'fhwt' -Root $gRoot3
        (Get-Item -LiteralPath (Join-Path $rtFw '.git\logs\refs\remotes\origin\main') -Force).LastWriteTime = (Get-Date).AddDays(-60)
        G -C $rtFw worktree add -q -b fwt (Join-Path $gRoot3 'fhwt-wt') | Out-Null
        $fwSha = (G -C $rtFw rev-parse HEAD | Out-String).Trim()
        [IO.File]::WriteAllText((Join-Path $rtFw '.git\worktrees\fhwt-wt\FETCH_HEAD'), "$fwSha`t`tbranch 'main' of $((Join-Path $gRemotes 'fhwt.git') -replace '\\', '/')`n")
        # 網路路徑：include 指到 //localhost/<磁碟>$/...（裡面定義了一個遠端），以及 .git 檔的 gitdir 指到 UNC。最後才寫入，之後不再對它們執行 git
        $toUnc = { param($p) '//localhost/' + $p.Substring(0, 1) + '$/' + ($p.Substring(3) -replace '\\', '/') }
        $rtUnc = New-TestRepo 'netinclude' -Root $gRoot3
        $incFile = Join-Path $work 'unc-include.cfg'; [IO.File]::WriteAllText($incFile, "[remote ""fromunc""]`n`turl = https://example.invalid/fromunc.git`n")
        [IO.File]::AppendAllText((Join-Path $rtUnc '.git\config'), "[include]`n`tpath = $(& $toUnc $incFile)`n")
        $rtUncGd = Join-Path $gRoot3 'netgitdir'; New-Item -ItemType Directory -Path $rtUncGd | Out-Null
        [IO.File]::WriteAllText((Join-Path $rtUncGd '.git'), "gitdir: $(& $toUnc (Join-Path $work 'nowhere\.git'))`n")
        # 第 5 輪：第 4 輪預檢的繞過方式，include 都指到同一個（定義了遠端 fromunc 的）檔案
        $incUnc = & $toUnc $incFile
        # 繞過 1：以反斜線結尾的註解行會「吃掉」下一行
        $rtB1 = New-TestRepo 'bypasscomment' -Root $gRoot3
        [IO.File]::AppendAllText((Join-Path $rtB1 '.git\config'), "[core]`n# note \`n[include]`n`tpath = $incUnc`n")
        $rtB1b = New-TestRepo 'bypasssemicolon' -Root $gRoot3
        [IO.File]::AppendAllText((Join-Path $rtB1b '.git\config'), "[core]`n`tbare = false ; x \`n[include]`n`tpath = $incUnc`n")
        # 繞過 2：%(prefix) 開頭的路徑
        $rtB2 = New-TestRepo 'bypassprefix' -Root $gRoot3
        [IO.File]::AppendAllText((Join-Path $rtB2 '.git\config'), "[include]`n`tpath = %(prefix)/$incUnc`n")
        # 繞過 3：/\主機\分享（一個斜線加一個反斜線）
        $rtB3 = New-TestRepo 'bypassslash' -Root $gRoot3
        [IO.File]::AppendAllText((Join-Path $rtB3 '.git\config'), "[include]`n`tpath = /\\$($incUnc.Substring(2) -replace '/', '\\')`n")
        # 繞過 4：mailmap.file 指到 UNC
        $rtB4 = New-TestRepo 'bypassmailmap' -Root $gRoot3
        [IO.File]::AppendAllText((Join-Path $rtB4 '.git\config'), "[mailmap]`n`tfile = $(& $toUnc (Join-Path $work 'nope.mailmap'))`n")
        # 繞過 5：索引裡有沒列在 .gitmodules 的 gitlink，sub\.git 指到 UNC
        $rtB5 = New-TestRepo 'bypassgitlink' -Root $gRoot3
        G -C $rtB5 update-index --add --cacheinfo "160000,$((G -C $rtB5 rev-parse HEAD | Out-String).Trim()),sub" | Out-Null
        G -C $rtB5 commit -q -m gitlink | Out-Null; G -C $rtB5 push -q | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $rtB5 'sub') | Out-Null
        [IO.File]::WriteAllText((Join-Path $rtB5 'sub\.git'), "gitdir: $(& $toUnc (Join-Path $work 'nowhere-sub.git'))`n")
        # 對照：https 遠端的一般專案不能被誤判
        $rtHttps = New-TestRepo 'httpsremote' -Root $gRoot3 -NoRemote
        G -C $rtHttps remote add origin https://github.com/example/https-remote.git | Out-Null
        # 第 6 輪 B-1：\??\UNC\ 與 /??/UNC/ 寫法（跳脫後沒有連續分隔字元）。物件只在「UNC 端」（uncsrc6，不在掃描範圍）的提交
        $uncSrc = New-TestRepo 'uncsrc6' -Root $work -NoRemote
        [IO.File]::WriteAllText((Join-Path $uncSrc 'only.txt'), 'only'); G -C $uncSrc add -A | Out-Null; G -C $uncSrc commit -q -m only-unc | Out-Null
        $uncSha = (G -C $uncSrc rev-parse HEAD | Out-String).Trim()
        $toQQ = { param([string]$p, [string]$s) $u = '127.0.0.1\' + $p.Substring(0, 1) + '$\' + $p.Substring(3); if ($s -eq '/') { '/??/UNC/' + ($u -replace '\\', '/') } else { '\??\UNC\' + $u } }
        foreach ($fm in @(@('bs', '\'), @('fs', '/'))) {
            # alternates：每一行都是路徑
            $ra = New-TestRepo "b1alt-$($fm[0])" -Root $gRoot3 -Files @{ 'package.json' = '{}'; '.gitignore' = "node_modules/`n" }
            New-Item -ItemType Directory -Path (Join-Path $ra 'node_modules\a') -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $ra 'node_modules\a\i.js'), 'x')
            New-Item -ItemType Directory -Path (Join-Path $ra '.git\objects\info') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $ra '.git\objects\info\alternates'), (& $toQQ (Join-Path $uncSrc '.git\objects') $fm[1]) + "`n")
            [IO.File]::WriteAllText((Join-Path $ra '.git\refs\heads\onlyunc'), "$uncSha`n")
            # core.worktree（設定檔裡的反斜線要跳脫）
            $rw = New-TestRepo "b1cwt-$($fm[0])" -Root $gRoot3
            [IO.File]::AppendAllText((Join-Path $rw '.git\config'), "[core]`n`tworktree = $((& $toQQ $uncSrc $fm[1]) -replace '\\', '\\')`n")
            # worktrees/<名稱>/gitdir
            $rg = New-TestRepo "b1wtgd-$($fm[0])" -Root $gRoot3
            New-Item -ItemType Directory -Path (Join-Path $rg '.git\worktrees\far') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $rg '.git\worktrees\far\gitdir'), (& $toQQ (Join-Path $uncSrc '.git') $fm[1]) + "`n")
            [IO.File]::WriteAllText((Join-Path $rg '.git\worktrees\far\commondir'), "../..`n")
            [IO.File]::WriteAllText((Join-Path $rg '.git\worktrees\far\HEAD'), "$uncSha`n")
        }
        # 對照：一般的相對 alternates 與一般的 worktree 不被誤判
        $rtRelAlt = New-TestRepo 'relalt6' -Root $gRoot3
        New-Item -ItemType Directory -Path (Join-Path $rtRelAlt '.git\objects\info') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $rtRelAlt '.git\objects\info\alternates'), "../../../uncsrc6/.git/objects`n")
        $rtPlainWt = New-TestRepo 'plainwt6' -Root $gRoot3
        G -C $rtPlainWt remote set-url --push origin git@github.com:example/plain.git | Out-Null
        G -C $rtPlainWt worktree add -q -b pw6 (Join-Path $gRoot3 'plainwt6-wt') | Out-Null
        $rtSession = Join-Path $work 'gp-session-remote'
        $oldPath = $env:PATH
        try {
            $env:PATH = "$gitBin;$env:PATH"
            $rtOut = Run 'scan-git-projects.ps1' @('-SessionDir', $rtSession, '-Roots', $gRoot3, '-RecentDays', '0')
        } finally { $env:PATH = $oldPath }
        $rt = Read-PccJson (Join-Path $rtSession 'git-projects.json')
        $wtBy = @{}; $repoBy = @{}
        foreach ($r in @($rt.repos)) { $repoBy[(Split-Path $r.MainPath -Leaf)] = $r; foreach ($w in @($r.Worktrees)) { $wtBy[(Split-Path $w.Path -Leaf)] = $w } }
        Assert ($null -ne $rt -and $rt.remoteData.fetch -eq $false -and $rt.remoteData.note -match '可能不是最新' -and $rtOut -match '依上次 fetch 的紀錄') "結果與文字輸出都註明依上次 fetch 的紀錄（輸出：$($rtOut.Trim() -replace '\s+', ' ')）"
        Assert (-not (Test-Path -LiteralPath $mkVcs) -and -not (Test-Path -LiteralPath $mkUp2) -and -not (Test-Path -LiteralPath $mkName)) '掃描不執行任何網路操作：remote helper、uploadpack、長得像選項的遠端名稱都沒有留下標記'
        Assert (-not (Test-Path -LiteralPath (Join-Path $rtNet '.git\FETCH_HEAD'))) '掃描不 fetch：沒有產生 FETCH_HEAD'
        $okB = @($repoBy['pushed'].Branches)[0]
        Assert ($wtBy['pushed'].Verdict -eq 'removable' -and $okB.Status -eq 'ok' -and $okB.Unpushed -eq 0 -and $okB.UpstreamUpdated -and $repoBy['pushed'].RemoteStatus -eq 'recorded' -and $repoBy['pushed'].LastFetch) "有 upstream 且已推送：可移除並附紀錄時間（$(Why 'pushed')；$($okB.UpstreamUpdated)）"
        $ahB = @($repoBy['ahead'].Branches)[0]
        Assert ((HasReason 'ahead' 'unpushed') -and $ahB.Status -eq 'unpushed' -and $ahB.Unpushed -eq 1) "比 upstream 多出提交：保留（$(Why 'ahead')）"
        Assert ((HasReason 'noupstream' 'no-upstream') -and $wtBy['noupstream'].Verdict -ne 'removable') "有分支沒有 upstream：保留（$(Why 'noupstream')）"
        Assert ((HasReason 'gone' 'upstream-gone') -and $wtBy['gone'].Verdict -ne 'removable') "upstream 的 ref 不存在：保留（$(Why 'gone')）"
        Assert ((HasReason 'stale' 'remote-stale') -and $wtBy['stale'].Verdict -ne 'removable' -and $repoBy['stale'].RemoteStatus -eq 'stale') "遠端紀錄超過 30 天：保留（$(Why 'stale')）"
        Assert (@($wtBy.Values | Where-Object { @($_.Reasons).Count -ne @($_.ReasonText).Count }).Count -eq 0) '新的原因都有文字說明'
        Assert ((HasReason 'tagonly' 'local-refs') -and $wtBy['tagonly'].Verdict -ne 'removable' -and $repoBy['tagonly'].LocalRefOnly -eq 1) "第 4 輪：只在本機 annotated tag 上的提交讓主資料夾保留（$(Why 'tagonly')）"
        Assert ((HasReason 'keepref' 'local-refs') -and $wtBy['keepref'].Verdict -ne 'removable') "第 4 輪：只在自訂 refs/keep/… 上的提交讓主資料夾保留（$(Why 'keepref')）"
        Assert ((HasReason 'stashonly' 'stash') -and -not (HasReason 'stashonly' 'local-refs')) "第 4 輪：stash 不算成本機 ref（$(Why 'stashonly')）"
        Assert ((HasReason 'selfremote' 'self-remote') -and $wtBy['selfremote'].Verdict -ne 'removable' -and @($repoBy['selfremote'].SelfRemotes) -contains 'self' -and (HasReason 'selfremote' 'unpushed')) "第 4 輪：指回自己的遠端不算已推送（$(Why 'selfremote')）"
        Assert ((HasReason 'unmerged' 'unmerged-branch') -and $wtBy['unmerged'].Verdict -ne 'removable') "第 4 輪：已推送但沒合併進預設分支的分支讓主資料夾保留（$(Why 'unmerged')）"
        $fhB = @($repoBy['fhother'].Branches | Where-Object Name -eq 'main')[0]
        Assert ($fhB.Status -eq 'remote-stale' -and (HasReason 'fhother' 'remote-stale')) "第 4 輪：FETCH_HEAD 記錄的是另一個遠端時，不拿來當 origin 的紀錄時間（$($fhB.Status)；$(Why 'fhother')）"
        $fwB = @($repoBy['fhwt'].Branches | Where-Object Name -eq 'main')[0]
        Assert ($fwB.Status -eq 'ok' -and $repoBy['fhwt'].RemoteStatus -eq 'recorded') "第 4 輪：讀取 linked worktree 自己的 FETCH_HEAD（$($fwB.Status)、$($repoBy['fhwt'].RemoteStatus)）"
        Assert ((HasReason 'netinclude' 'network-path') -and $wtBy['netinclude'].Verdict -eq 'keep' -and -not (@($repoBy['netinclude'].Remotes | ForEach-Object Name) -contains 'fromunc') -and (@($wtBy['netinclude'].ReasonText) -join ' ') -match 'config line \d+') "第 4 輪：include.path 指到 UNC 時不執行 git，判為保留並列出設定（$(@($wtBy['netinclude'].ReasonText) -join ' ')）"
        Assert ((HasReason 'netgitdir' 'network-path') -and $wtBy['netgitdir'].Verdict -eq 'keep') "第 4 輪：.git 檔的 gitdir 指到 UNC 時不執行 git（$(Why 'netgitdir')）"
        $blocked = { param($n) (HasReason $n 'network-path') -or (HasReason $n 'unverified-paths') }
        $noUnc = { param($n) $repoBy.ContainsKey($n) -and -not (@($repoBy[$n].Remotes | ForEach-Object Name) -contains 'fromunc') -and $repoBy[$n].RemoteStatus -eq 'error' }
        Assert ((& $blocked 'bypasscomment') -and (& $noUnc 'bypasscomment') -and (@($wtBy['bypasscomment'].ReasonText) -join ' ') -match 'continuation') "第 5 輪繞過 1：以反斜線結尾的註解行，不執行 git（$(Why 'bypasscomment')）"
        Assert ((& $blocked 'bypasssemicolon') -and (& $noUnc 'bypasssemicolon')) "第 5 輪繞過 1：值後面 ; 註解以反斜線結尾，不執行 git（$(Why 'bypasssemicolon')）"
        Assert ((& $blocked 'bypassprefix') -and (& $noUnc 'bypassprefix') -and (@($wtBy['bypassprefix'].ReasonText) -join ' ') -match 'prefix') "第 5 輪繞過 2：%(prefix) 開頭的路徑，不執行 git（$(Why 'bypassprefix')）"
        Assert ((HasReason 'bypassslash' 'network-path') -and (& $noUnc 'bypassslash')) "第 5 輪繞過 3：/\主機\分享，不執行 git（$(Why 'bypassslash')）"
        Assert ((HasReason 'bypassmailmap' 'network-path') -and (& $noUnc 'bypassmailmap')) "第 5 輪繞過 4：mailmap.file 指到 UNC，不執行 git（$(Why 'bypassmailmap')）"
        Assert ((HasReason 'bypassgitlink' 'network-path') -and $wtBy['bypassgitlink'].Verdict -eq 'keep' -and $wtBy['bypassgitlink'].Modified -eq 0 -and (@($wtBy['bypassgitlink'].ReasonText) -join ' ') -match 'sub\\\.git') "第 5 輪繞過 5：沒列在 .gitmodules 的 gitlink 的 .git 指到 UNC，不執行 git status（$(Why 'bypassgitlink')）"
        Assert ($repoBy['httpsremote'].RemoteStatus -ne 'error' -and -not (HasReason 'httpsremote' 'network-path') -and -not (HasReason 'httpsremote' 'unverified-paths') -and @($repoBy['httpsremote'].Remotes)[0].Url -match '^https://') "第 5 輪對照：https 遠端的一般專案不被誤判（$(Why 'httpsremote')）"
        Assert ($rt.scope.default -eq $false -and @($rt.scope.roots).Count -eq 1 -and $rtOut -match '掃描範圍') "第 5 輪：結果與文字輸出列出實際掃描的範圍（$(@($rt.scope.roots) -join ', ')）"
        foreach ($f in 'bs', 'fs') {
            $lbl = if ($f -eq 'bs') { '\??\UNC\' } else { '/??/UNC/' }
            foreach ($n in "b1alt-$f", "b1cwt-$f", "b1wtgd-$f") {
                Assert ((& $blocked $n) -and $repoBy[$n].RemoteStatus -eq 'error' -and @($repoBy[$n].Branches).Count -eq 0) "第 6 輪 B-1：$n（$lbl）不執行 git，UNC 端的提交沒被讀到（$(Why $n)；$(@($wtBy[$n].ReasonText) -join ' ')）"
            }
        }
        Assert ((@($wtBy['b1alt-bs'].ReasonText) -join ' ') -match 'alternates line 1: not an allowed local path') "第 6 輪 B-1：原因列出 alternates 的行號（$(@($wtBy['b1alt-bs'].ReasonText) -join ' ')）"
        $prQQ = Run 'remove-worktree.ps1' @('-SessionDir', $rtSession, '-Repo', (Join-Path $gRoot3 'b1wtgd-bs'), '-Prune', '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $gRoot3 'b1wtgd-bs\.git\worktrees\far\gitdir')) -and $prQQ -match 'worktrees/far/gitdir') "第 6 輪 B-1：-Prune -Apply 遇到 \??\UNC\ 的 worktree 紀錄時拒絕、不執行 git（$($prQQ.Trim() -replace '\s+', ' ')）"
        $caQQ = Run 'clean-project-artifacts.ps1' @('-SessionDir', $rtSession, '-Path', (Join-Path $gRoot3 'b1alt-fs\node_modules'), '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $gRoot3 'b1alt-fs\node_modules\a\i.js')) -and $caQQ -match 'alternates') "第 6 輪 B-1：clean-project-artifacts -Apply 遇到 /??/UNC/ 的 alternates 時略過（$($caQQ.Trim() -replace '\s+', ' ')）"
        foreach ($n in 'relalt6', 'plainwt6', 'plainwt6-wt') { Assert (-not (& $blocked $n) -and $wtBy.ContainsKey($n)) "第 6 輪對照：$n 不被誤判（$(Why $n)）" }
        $gpNf = Join-Path $work 'gp-session-en'
        Run 'scan-git-projects.ps1' @('-SessionDir', $gpNf, '-Roots', $rtStale, '-RecentDays', '0', '-Lang', 'en') | Out-Null
        $gpN = Read-PccJson (Join-Path $gpNf 'git-projects.json')
        $nfW = @($gpN.repos)[0].Worktrees[0]
        Assert (@($nfW.Reasons) -contains 'remote-stale' -and (@($nfW.ReasonText) -join ' ') -notmatch '[一-鿿]' -and $gpN.remoteData.note -notmatch '[一-鿿]') "英文的原因與說明沒有中文（$(@($nfW.Reasons) -join ', ')）"

        Write-Host '== 逾時的 git 指令會被結束 =='
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $slow = Invoke-PccGit -Repo $gClean -Arguments @('-c', 'alias.pccslow=!sleep 60', 'pccslow') -TimeoutSeconds 2
        $sw.Stop()
        Assert ($slow.TimedOut -and $sw.Elapsed.TotalSeconds -lt 30) "逾時後結束程序（$([math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒）"

        Write-Host '== clean-project-artifacts：預覽、執行、拒絕沒被忽略的資料夾 =='
        $nmDir = Join-Path $gArt 'node_modules'
        $caOut = Run 'clean-project-artifacts.ps1' @('-SessionDir', $gpSession, '-Path', $nmDir)
        Assert ((Test-Path $nmDir) -and $caOut -match '預覽') "預設只預覽（$($caOut.Trim() -replace '\s+', ' ')）"
        Run 'clean-project-artifacts.ps1' @('-SessionDir', $gpSession, '-Path', $nmDir, '-Apply') | Out-Null
        Assert (-not (Test-Path $nmDir)) '加 -Apply 刪除被忽略的 node_modules'
        Assert ((Test-Path (Join-Path $gArt '.env')) -and (Test-Path (Join-Path $gArt 'package.json'))) '.env 與專案檔保留'
        $artAct = @(Read-PccActions $gpSession | Where-Object { $_.category -eq 'project-artifacts' -and $_.result -eq 'done' })
        Assert ($artAct.Count -eq 1 -and $artAct[0].reversible -eq 'reinstall' -and $artAct[0].undoHint -match 'npm install') '動作紀錄寫明重新產生的方式'
        $nmDir2 = Join-Path $gNm 'node_modules'
        $caOut2 = Run 'clean-project-artifacts.ps1' @('-SessionDir', $gpSession, '-Path', $nmDir2, '-Apply')
        Assert ((Test-Path $nmDir2) -and $caOut2 -match '\.gitignore') "沒被 .gitignore 排除的 node_modules 不刪（$($caOut2.Trim() -replace '\s+', ' ')）"
        $caOut3 = Run 'clean-project-artifacts.ps1' @('-SessionDir', $gpSession, '-Path', (Join-Path $gClean 'README.md'), '-Apply')
        Assert ((Test-Path (Join-Path $gClean 'README.md')) -and $caOut3 -match '不是資料夾') '不是資料夾的路徑不刪'

        Write-Host '== remove-worktree：只移除乾淨的 worktree，不動主資料夾 =='
        $rwMain = Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Path', $gClean, '-Apply')
        Assert ((Test-Path (Join-Path $gClean 'README.md')) -and $rwMain -match '主資料夾') "拒絕移除專案的主資料夾（$($rwMain.Trim() -replace '\s+', ' ')）"
        $rwDirty = Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Path', $gWtDirty, '-Apply')
        Assert ((Test-Path (Join-Path $gWtDirty 'README.md')) -and $rwDirty -match '未提交的修改') "拒絕移除有修改的 worktree（$($rwDirty.Trim() -replace '\s+', ' ')）"
        $rwPrev = Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Path', $gFeat)
        Assert ((Test-Path $gFeat) -and $rwPrev -match '預覽' -and $rwPrev -match 'feat') "預設只預覽，並說明分支會保留（$($rwPrev.Trim() -replace '\s+', ' ')）"
        Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Path', $gFeat, '-Apply') | Out-Null
        Assert (-not (Test-Path $gFeat)) '加 -Apply 移除乾淨的 worktree'
        Assert ((G -C $gWt branch --list feat) -match 'feat') '移除 worktree 後分支還在'
        $rwAct = @(Read-PccActions $gpSession | Where-Object { $_.action -eq 'worktree-remove' -and $_.result -eq 'done' })
        Assert ($rwAct.Count -eq 1 -and $rwAct[0].reversible -eq 'yes' -and $rwAct[0].undoHint -match 'worktree add') '動作紀錄附上重新建立 worktree 的指令'
        $prPrev = Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Repo', $gWt, '-Prune')
        Assert ($prPrev -match 'wtrepo-gone' -and (G -C $gWt worktree list --porcelain) -match 'wtrepo-gone') "-Prune 預覽列出要清除的紀錄但不動（$($prPrev.Trim() -replace '\s+', ' ')）"
        Run 'remove-worktree.ps1' @('-SessionDir', $gpSession, '-Repo', $gWt, '-Prune', '-Apply') | Out-Null
        Assert ((G -C $gWt worktree list --porcelain) -notmatch 'wtrepo-gone') '-Prune -Apply 清除資料夾已不在的 worktree 紀錄'
        Write-Host '== 回歸：junction、showUntrackedFiles=no、repo 設定裡的指令、產物裡的 .git =='
        $gRoot2 = Join-Path $work 'gitroot2'; New-Item -ItemType Directory -Path $gRoot2 | Out-Null; $gRoot2 = Get-PccResolved $gRoot2
        # B1：worktree 裡被忽略的 logs 是指向外部資料夾的 junction
        $lnRepo = New-TestRepo 'linkrepo' -Root $gRoot2
        $lnWt = Join-Path $gRoot2 'linkrepo-wt'
        G -C $lnRepo worktree add -q -b linkwt $lnWt | Out-Null
        [IO.File]::WriteAllText((Join-Path $lnWt '.gitignore'), "logs/`n")
        G -C $lnWt add -A | Out-Null; G -C $lnWt commit -q -m ignore-logs | Out-Null
        $outside = Join-Path $work 'outside-data'; New-Item -ItemType Directory -Path $outside | Out-Null
        [IO.File]::WriteAllText((Join-Path $outside 'keep.txt'), 'precious')
        New-Item -ItemType Junction -Path (Join-Path $lnWt 'logs') -Target $outside | Out-Null
        # B2：repo 設了 status.showUntrackedFiles=no，worktree 裡有未追蹤的檔案
        $huRepo = New-TestRepo 'hideuntracked' -Root $gRoot2
        G -C $huRepo config status.showUntrackedFiles no | Out-Null
        $huWt = Join-Path $gRoot2 'hideuntracked-wt'
        G -C $huRepo worktree add -q -b huwt $huWt | Out-Null
        [IO.File]::WriteAllText((Join-Path $huWt 'notes.txt'), 'only here')
        # B3：repo 設定裡的 core.fsmonitor、filter 都會執行指令；掃描不能執行它們
        $fmRepo = New-TestRepo 'cmdrepo' -Root $gRoot2 -Files @{ 'README.md' = 'hi'; 'a.txt' = 'a'; '.gitattributes' = "*.txt filter=evil`n" }
        $mkFs = Join-Path $work 'marker-fsmonitor.txt'; $mkFi = Join-Path $work 'marker-filter.txt'
        G -C $fmRepo config core.fsmonitor "echo ran > '$($mkFs -replace '\\', '/')'; exit 1 #" | Out-Null
        G -C $fmRepo config filter.evil.clean "echo ran > '$($mkFi -replace '\\', '/')'; cat" | Out-Null
        # 改掉修改時間，git status 就得重新讀檔案內容（會用到 clean filter）
        (Get-Item -LiteralPath (Join-Path $fmRepo 'a.txt')).LastWriteTime = (Get-Date).AddMinutes(-10)
        # B4：被忽略的 node_modules 裡有另一個只在本機、有提交的 git 專案
        $naRepo = New-TestRepo 'nestedart' -Root $gRoot2 -Files @{ 'package.json' = '{}'; '.gitignore' = "node_modules/`n" }
        $inner = Join-Path $naRepo 'node_modules\dep'; New-Item -ItemType Directory -Path $inner -Force | Out-Null
        G -C $inner -c init.defaultBranch=main init -q | Out-Null
        [IO.File]::WriteAllText((Join-Path $inner 'index.js'), 'local work'); G -C $inner add -A | Out-Null; G -C $inner commit -q -m local-only | Out-Null
        # 建議 3：乾淨的 worktree，被忽略的 logs 會一起刪掉，預覽要列出
        $plRepo = New-TestRepo 'plainrepo' -Root $gRoot2
        $plWt = Join-Path $gRoot2 'plainrepo-wt'
        G -C $plRepo worktree add -q -b plainwt $plWt | Out-Null
        [IO.File]::WriteAllText((Join-Path $plWt '.gitignore'), "logs/`n")
        G -C $plWt add -A | Out-Null; G -C $plWt commit -q -m ignore-logs | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $plWt 'logs') | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $plWt 'logs\app.log'), (New-Object byte[] 3000))
        # 建議 1：worktree 本身乾淨，但它的 git 管理資料夾（.git\worktrees\<名稱>）裡有指向外部的 junction
        $gdRepo = New-TestRepo 'gitdirlink' -Root $gRoot2
        $gdWt = Join-Path $gRoot2 'gitdirlink-wt'; $gdGone = Join-Path $gRoot2 'gitdirlink-gone'
        G -C $gdRepo worktree add -q -b gdwt $gdWt | Out-Null
        G -C $gdRepo worktree add -q -b gdgone $gdGone | Out-Null
        $outside2 = Join-Path $work 'outside-data2'; New-Item -ItemType Directory -Path $outside2 | Out-Null
        [IO.File]::WriteAllText((Join-Path $outside2 'keep.txt'), 'precious')
        New-Item -ItemType Junction -Path (Join-Path $gdRepo '.git\worktrees\gitdirlink-wt\evil') -Target $outside2 | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $gdRepo '.git\worktrees\gitdirlink-gone\evil') -Target $outside2 | Out-Null
        Remove-PccTree -Path $gdGone
        # 建議 5：被忽略的 node_modules 裡有 bare repo（沒有 .git，只有 HEAD、objects、refs）
        $brRepo = New-TestRepo 'barenest' -Root $gRoot2 -Files @{ 'package.json' = '{}'; '.gitignore' = "node_modules/`n" }
        $brInner = Join-Path $brRepo 'node_modules\mirror.git'
        G -c init.defaultBranch=main init -q --bare $brInner | Out-Null
        G -C $brRepo push -q $brInner main | Out-Null

        $rgSession = Join-Path $work 'gp-session-regress'
        $rgOut = Run 'scan-git-projects.ps1' @('-SessionDir', $rgSession, '-Roots', $gRoot2, '-RecentDays', '0', '-MinArtifactMB', '0')
        $rg = Read-PccJson (Join-Path $rgSession 'git-projects.json')
        $wtBy = @{}; $repoBy = @{}
        foreach ($r in @($rg.repos)) { $repoBy[(Split-Path $r.MainPath -Leaf)] = $r; foreach ($w in @($r.Worktrees)) { $wtBy[(Split-Path $w.Path -Leaf)] = $w } }
        Assert ($null -ne $rg -and $wtBy.ContainsKey('linkrepo-wt')) "回歸掃描產生結果（輸出：$($rgOut.Trim() -replace '\s+', ' ')）"
        Assert ($wtBy['linkrepo-wt'].Verdict -ne 'removable' -and (HasReason 'linkrepo-wt' 'links')) "B1：worktree 裡有 junction 時不判為可移除（$(Why 'linkrepo-wt')）"
        Assert ($wtBy['hideuntracked-wt'].Verdict -ne 'removable' -and (HasReason 'hideuntracked-wt' 'untracked')) "B2：showUntrackedFiles=no 時仍看得到未追蹤的檔案（$(Why 'hideuntracked-wt')）"
        Assert (-not (Test-Path -LiteralPath $mkFs)) 'B3：掃描不會執行 repo 設定的 core.fsmonitor'
        Assert (-not (Test-Path -LiteralPath $mkFi)) 'B3：掃描不會執行 repo 設定的 filter（clean）'
        Assert ($wtBy['nestedart'].Verdict -ne 'removable' -and (HasReason 'nestedart' 'nested-repos') -and @($wtBy['nestedart'].Artifacts).Count -eq 0) "B4：產物資料夾裡有 .git 時主資料夾不判為可移除、產物不列出（$(Why 'nestedart')）"
        Assert ($repoBy['plainrepo'].RemoteStatus -eq 'recorded' -and $wtBy['plainrepo-wt'].Verdict -eq 'removable') "對照：沒有問題的 worktree 仍判為可移除（$(Why 'plainrepo-wt')）"
        Assert ($wtBy['barenest'].Verdict -ne 'removable' -and (HasReason 'barenest' 'nested-repos') -and @($wtBy['barenest'].Artifacts).Count -eq 0) "建議 5：產物資料夾裡有 bare repo 時主資料夾不判為可移除、產物不列出（$(Why 'barenest')）"

        $gd = Get-PccGitGuard -Repo $fmRepo
        $cfg = @($gd.Config)
        Assert ($gd.Ok -and @($cfg | Where-Object { $_ -like 'filter.evil.clean=*' }).Count -eq 1 -and -not ($cfg -match 'echo ran')) "B3：repo 設定的 filter 被覆寫成空值（$($cfg -join ' ')）"
        # 建議 3：已暫存的子模組指標變更。第 5 輪起 status 完全不碰子模組（--ignore-submodules=all），改由索引裡的 gitlink 數量判斷保留
        $smLib = New-TestRepo 'smlib' -Root $gRoot2 -NoRemote
        $smRepo = New-TestRepo 'smparent' -Root $gRoot2 -NoRemote
        G -C $smRepo -c protocol.file.allow=always submodule add -q $smLib lib | Out-Null
        G -C $smRepo commit -q -m add-sub | Out-Null
        $smBase = Get-PccWorktreeState -Path $smRepo
        [IO.File]::WriteAllText((Join-Path $smRepo 'lib\new.txt'), 'n'); G -C (Join-Path $smRepo 'lib') add -A | Out-Null; G -C (Join-Path $smRepo 'lib') commit -q -m sub-more | Out-Null
        G -C $smRepo add lib | Out-Null
        $smState = Get-PccWorktreeState -Path $smRepo
        Assert ($smBase.Ok -and $smBase.Gitlinks -eq 1 -and $smState.Ok -and $smState.Gitlinks -eq 1) "建議 3：有子模組（gitlink）時 Gitlinks 大於 0，掃描與移除都會保留（之前 $($smBase.Gitlinks)、之後 $($smState.Gitlinks)）"
        $smWt = Join-Path $gRoot2 'smparent-wt'; G -C $smRepo worktree add -q -b smwt $smWt | Out-Null
        $rwSm = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $smWt, '-Apply')
        Assert ((Test-Path -LiteralPath $smWt) -and $rwSm -match 'gitlink') "第 5 輪：索引裡有 gitlink 的 worktree 拒絕移除（$($rwSm.Trim() -replace '\s+', ' ')）"

        $rwLink = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $lnWt, '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $outside 'keep.txt')) -and (Test-Path -LiteralPath $lnWt) -and $rwLink -match 'junction') "B1：有 junction 的 worktree 拒絕移除，外部資料還在（$($rwLink.Trim() -replace '\s+', ' ')）"
        $rwHu = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $huWt, '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $huWt 'notes.txt')) -and $rwHu -match '未追蹤') "B2：showUntrackedFiles=no 時仍拒絕移除有未追蹤檔案的 worktree（$($rwHu.Trim() -replace '\s+', ' ')）"
        $caNa = Run 'clean-project-artifacts.ps1' @('-SessionDir', $rgSession, '-Path', (Join-Path $naRepo 'node_modules'), '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $inner '.git')) -and (Test-Path -LiteralPath (Join-Path $inner 'index.js')) -and $caNa -match '其他 git 專案' -and [regex]::Matches($caNa, [regex]::Escape((Join-Path $inner '.git'))).Count -eq 1) "B4：產物資料夾裡有 .git 時不刪，.git 只列一次（$($caNa.Trim() -replace '\s+', ' ')）"
        $rwGd = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $gdWt, '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $outside2 'keep.txt')) -and (Test-Path -LiteralPath $gdWt) -and $rwGd -match 'junction') "建議 1：git 管理資料夾裡有 junction 時拒絕移除 worktree（$($rwGd.Trim() -replace '\s+', ' ')）"
        $prGd = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Repo', $gdRepo, '-Prune', '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $outside2 'keep.txt')) -and (G -C $gdRepo worktree list --porcelain) -match 'gitdirlink-gone' -and $prGd -match 'junction') "建議 1：-Prune 要刪的管理資料夾裡有 junction 時拒絕（$($prGd.Trim() -replace '\s+', ' ')）"
        $caBr = Run 'clean-project-artifacts.ps1' @('-SessionDir', $rgSession, '-Path', (Join-Path $brRepo 'node_modules'), '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $brInner 'HEAD')) -and $caBr -match '其他 git 專案') "建議 5：產物資料夾裡有 bare repo 時不刪（$($caBr.Trim() -replace '\s+', ' ')）"
        $rwPl = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $plWt)
        Assert ((Test-Path -LiteralPath $plWt) -and $rwPl -match 'logs' -and $rwPl -match '3 KB' -and $rwPl -match '可重新產生') "建議 3：預覽列出會一起刪掉的被忽略資料夾與大小（$($rwPl.Trim() -replace '\s+', ' ')）"
        Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $plWt, '-Apply') | Out-Null
        Assert (-not (Test-Path -LiteralPath $plWt)) '對照：沒有問題的 worktree 加 -Apply 會移除'
        Assert (-not (Test-Path -LiteralPath $mkFs) -and -not (Test-Path -LiteralPath $mkFi)) 'B3：全部做完後仍沒有任何標記檔'
        Write-Host '== 第 4 輪：執行 git 前的網路路徑預檢 =='
        $toUnc2 = { param($p) '//localhost/' + $p.Substring(0, 1) + '$/' + ($p.Substring(3) -replace '\\', '/') }
        Assert (@(Get-PccGitNetworkRisk -Path $gClean).Count -eq 0 -and @(Get-PccGitNetworkRisk -Path $plRepo).Count -eq 0) '一般的本機專案沒有網路路徑'
        Assert ((Test-PccPathRemote '\\srv\share\x') -and (Test-PccPathRemote '//srv/share') -and (Test-PccPathRemote '\\?\UNC\srv\share') -and (Test-PccPathRemote 'file://srv/share/x') -and -not (Test-PccPathRemote 'file:///C:/x') -and -not (Test-PccPathRemote '\\?\C:\Windows') -and -not (Test-PccPathRemote $work)) 'UNC、帶主機的 file:// 判為網路路徑，本機路徑不是'
        $nrRepo = Join-Path $work 'netcheck'; G -c init.defaultBranch=main init -q $nrRepo | Out-Null
        $nrCfg = Join-Path $nrRepo '.git\config'; $nrBase = [IO.File]::ReadAllText($nrCfg)
        $nrCase = {
            param([string]$Extra, [string]$Expect, [string]$Name)
            [IO.File]::WriteAllText($nrCfg, $nrBase + $Extra)
            $got = @(Get-PccGitNetworkRisk -Path (Join-Path $nrRepo 'sub\dir'))
            Assert (($got -join ' | ') -match $Expect) "預檢找出$Name（$($got -join ' | ')）"
        }
        $sepMsg = 'line \d+: two consecutive path separators'
        & $nrCase "[core]`n`texcludesFile = ""\\\\srv\\share\\ex""`n" $sepMsg '引號裡跳脫的 core.excludesFile'
        & $nrCase "[core]`n`tattributesFile = //srv/a`n" $sepMsg ' core.attributesFile'
        & $nrCase "[core]`n`tworktree = \`n//srv/w`n" 'continuation' '用接續行寫的 core.worktree'
        & $nrCase "[includeIf ""gitdir:never/""]`n`tpath = //srv/inc.cfg`n" $sepMsg '條件不成立的 includeIf 也檢查'
        $nrInc = Join-Path $work 'netcheck-inc.cfg'; [IO.File]::WriteAllText($nrInc, "[core]`n`thooksPath = \\\\srv\\hooks`n")
        & $nrCase "[include]`n`tpath = $($nrInc -replace '\\', '/')`n" 'netcheck-inc\.cfg line 2' '本機 include 檔裡的 core.hooksPath'
        # 第 5 輪：極保守規則（每個繞過方式與「任何值含連續兩個分隔字元」）
        & $nrCase "[core]`n# note \`n[include]`n`tpath = //localhost/C$/x/inc.cfg`n" 'continuation' '以反斜線結尾的註解行'
        & $nrCase "[core]`n`tbare = false ; x \`n[include]`n`tpath = //localhost/C$/x/inc.cfg`n" 'continuation' '值後面的 ; 註解以反斜線結尾'
        & $nrCase "[include]`n`tpath = %(prefix)///localhost/C$/x/inc.cfg`n" 'prefix' ' %(prefix) 開頭的路徑'
        & $nrCase "[include]`n`tpath = /\\localhost\\C$\\x\\inc.cfg`n" $sepMsg ' /\主機\分享'
        & $nrCase "[mailmap]`n`tfile = \\\\127.0.0.1\\C$\\x\\mm`n" $sepMsg ' mailmap.file'
        & $nrCase "[user]`n`tname = a//b`n" $sepMsg '任何設定值裡的連續兩個斜線'
        & $nrCase "[alias]`n`tx = !echo a\\\\b`n" $sepMsg '任何設定值裡跳脫後的連續兩個反斜線'
        & $nrCase "[remote ""o""]`n`turl = file:///C:/x/repo.git`n" 'file:' ' file: 網址'
        & $nrCase "[core]`n`tbare`n[weird`n" 'unsupported' '看不懂的區段標頭'
        [IO.File]::WriteAllText($nrCfg, $nrBase + "[remote ""o""]`n`turl = https://github.com/example/x.git`n`tpushurl = git@github.com:example/x.git`n[http]`n`tproxy = http://127.0.0.1:8080`n")
        Assert (@(Get-PccGitNetworkRisk -Path $nrRepo).Count -eq 0) "https、ssh、http 網址不被誤判（$(@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' | ')）"
        # 第 6 輪：白名單
        $qqU = '\??\UNC\127.0.0.1\c$\x'; $qqF = '/??/UNC/127.0.0.1/c$/x'
        foreach ($v in @($qqU, $qqF, '//localhost/c$/x', '\\127.0.0.1\c$\x', 'Z:x', '%(prefix)/x', '~user/x', 'C:\x::$DATA', 'C:\GLOBALROOT\x', 'a|b', " C:\x", "C:\x`r")) {
            $sr = Resolve-PccSafeGitPath -Value $v -Bases @($work) -AllowTilde
            Assert ($sr.Why -and -not $sr.Path) "白名單擋下 [$($v -replace "`r", '\r')]（$($sr.Why)）"
        }
        foreach ($v in @('C:\Windows', 'C:/Windows/System32', 'rel/sub', '..\x', '~/x')) {
            $sr = Resolve-PccSafeGitPath -Value $v -Bases @($work) -AllowTilde
            Assert (-not $sr.Why -and $sr.Path -match '^[A-Za-z]:\\') "白名單接受本機路徑 [$v]（$($sr.Path)）"
        }
        Assert ($null -eq (Get-PccSafeGitOutputPath '//127.0.0.1/c$/x') -and $null -eq (Get-PccSafeGitOutputPath $qqU) -and (Get-PccSafeGitOutputPath ($work -replace '\\', '/'))) 'git 輸出的 UNC 路徑不會被開啟或還原'
        & $nrCase "[core]`n`texcludesFile = Z:x`n" 'drive-relative' ' Z:x 磁碟相對路徑'
        & $nrCase "[core]`n`tworktree = \\??\\UNC\\127.0.0.1\\c$\\x`n" 'device path' ' core.worktree 用 \??\UNC\'
        & $nrCase "[core]`n`tworktree = /??/UNC/127.0.0.1/c$/x`n" 'device path' ' core.worktree 用 /??/UNC/'
        & $nrCase "[user]`n`tname = a\\\\.\\\\b`n" 'device path' '設定值裡的 \\.\'
        & $nrCase "[core]`n`tattributesFile = ""%""""(prefix)/x""`n" 'prefix' '去引號後才出現的 %(prefix)'
        [IO.File]::WriteAllText($nrCfg, $nrBase + "[user]`n`tname = a`0b`n")
        Assert ((@(Get-PccGitNetworkRisk -Path (Join-Path $nrRepo 'sub\dir')) -join ' ') -match 'NUL') '設定檔含 NUL 時判為無法確認'
        [IO.File]::WriteAllText($nrCfg, $nrBase + "[include]`n`tpath = //localhost/C$/x.cfg`n", [Text.Encoding]::Unicode)
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'UTF-16') 'UTF-16 的設定檔判為無法確認'
        [IO.File]::WriteAllText($nrCfg, $nrBase)
        New-Item -ItemType Directory -Path (Join-Path $nrRepo '.git\objects\info') -Force | Out-Null
        $nrAlt = Join-Path $nrRepo '.git\objects\info\alternates'
        [IO.File]::WriteAllBytes($nrAlt, [byte[]](@(0xFF, 0xFE) + [Text.Encoding]::ASCII.GetBytes("C:/nowhere/objects`n\\127.0.0.1\c$\x\objects`n")))
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'UTF-16') 'B-2：開頭是 UTF-16 BOM 的 alternates 判為無法確認'
        [IO.File]::WriteAllText($nrAlt, "C:/nowhere/objects`r`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'alternates line 1: not an allowed local path: has leading or trailing whitespace') "alternates 行尾的 \r 視為內容，判為無法確認（$(@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ')）"
        [IO.File]::WriteAllText($nrAlt, "$qqU`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'alternates line 1') 'alternates 用 \??\UNC\ 判為無法確認'
        Remove-Item -LiteralPath $nrAlt
        # subst：指到本機資料夾的磁碟代號可以接受；指到網路位置的要擋（subst 不接受 UNC 時略過）
        $freeL = @([char[]]([int][char]'P'..[int][char]'Y') | Where-Object { -not (Test-Path "$($_):\") })[0]
        if ($freeL) {
            $sbDir = Join-Path $work 'subst-target'; New-Item -ItemType Directory -Path $sbDir | Out-Null
            & subst.exe "$($freeL):" $sbDir 2>&1 | Out-Null
            try {
                if (Test-Path "$($freeL):\") {
                    Assert ($null -eq (Get-PccUnsafePathReason "$($freeL):\x")) "subst 到本機資料夾的磁碟（$($freeL):）可以接受"
                } else { Write-Host "  （略過：無法建立 subst 磁碟）" }
            } finally { & subst.exe "$($freeL):" /D 2>&1 | Out-Null }
            # 磁碟檢查的結果在同一次執行內會快取；換一個 subst 目標前先清掉
            $script:PccDriveCheck = @{}
            $freeL2 = @([char[]]([int][char]'P'..[int][char]'Y') | Where-Object { -not (Test-Path "$($_):\") })[0]
            $sbOut = & subst.exe "$($freeL2):" '\\127.0.0.1\c$' 2>&1 | Out-String
            try {
                if ([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name -eq "$($freeL2):\" }) {
                    Assert ([bool](Get-PccUnsafePathReason "$($freeL2):\x")) "subst 到網路位置的磁碟（$($freeL2):）不接受（$(Get-PccUnsafePathReason "$($freeL2):\x")）"
                } else { Write-Host "  （略過：subst 不接受網路路徑：$($sbOut.Trim())）" }
            } finally { & subst.exe "$($freeL2):" /D 2>&1 | Out-Null; $script:PccDriveCheck = @{} }
        } else { Write-Host '  （略過：沒有空的磁碟代號可以測 subst）' }
        $nrGd = Join-Path $work 'netcheck-gd'; New-Item -ItemType Directory -Path $nrGd | Out-Null
        [IO.File]::WriteAllText((Join-Path $nrGd '.git'), "gitdir: /\localhost\C$\x\.git`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrGd) -join ' ') -match 'not an allowed local path') '.git 檔的 gitdir 用 /\主機 也擋下'
        Assert ((Test-PccPathRemote '/\localhost\C$\x') -and (Test-PccPathRemote '\/localhost/C$')) 'Test-PccPathRemote：一個斜線加一個反斜線也算 UNC'
        # mailmap：Invoke-PccGit 覆寫 log.mailmap、mailmap.file、mailmap.blob，repo 設定的 mailmap.file 不會被讀
        $mmRepo = Join-Path $work 'mailmaprepo'; G -c init.defaultBranch=main init -q $mmRepo | Out-Null
        [IO.File]::WriteAllText((Join-Path $mmRepo 'a.txt'), 'a'); G -C $mmRepo add -A | Out-Null; G -C $mmRepo commit -q -m a | Out-Null
        $mmName = (G -C $mmRepo log -1 --format=%an | Out-String).Trim(); $mmMail = (G -C $mmRepo log -1 --format=%ae | Out-String).Trim()
        $mmFile = Join-Path $work 'mm.txt'; [IO.File]::WriteAllText($mmFile, "Mapped <$mmMail>`n")
        G -C $mmRepo config mailmap.file ($mmFile -replace '\\', '/') | Out-Null
        Assert ((G -C $mmRepo log -1 --format=%aN | Out-String).Trim() -eq 'Mapped') '對照：git 本身會讀 mailmap.file'
        $mmG = Invoke-PccGit -Repo $mmRepo -Arguments @('log', '-1', '--format=%aN')
        Assert ($mmG.Code -eq 0 -and $mmG.Out.Trim() -eq $mmName -and $mmName -ne 'Mapped') "Invoke-PccGit 不讀 repo 設定的 mailmap.file（$($mmG.Out.Trim())）"
        # 預設掃描範圍：只找開發資料夾，下載、OneDrive 等排除
        $fpr = Join-Path $work 'fake-profile'
        foreach ($d in 'source', 'Code\inner', 'Downloads\GitHub', 'OneDrive\Documents\GitHub', 'Desktop', 'Videos') { New-Item -ItemType Directory -Path (Join-Path $fpr $d) -Force | Out-Null }
        $fdr = Join-Path $work 'fake-drive'; foreach ($d in 'src', 'Downloads', 'Users') { New-Item -ItemType Directory -Path (Join-Path $fdr $d) -Force | Out-Null }
        $dfr = Get-PccGitDefaultRoots -UserProfile $fpr -Documents (Join-Path $fpr 'OneDrive\Documents') -DriveRoots @($fdr) -Excluded @((Join-Path $fpr 'Downloads'), (Join-Path $fpr 'OneDrive'))
        $workR = Get-PccResolved $work
        $dfRoots = @($dfr.Roots | ForEach-Object { $_.Substring($workR.Length).TrimStart('\') })
        Assert (($dfRoots -join '|') -eq 'fake-profile\source|fake-profile\Code|fake-drive\src' -and @($dfr.Skipped | Where-Object Reason -eq 'excluded').Count -eq 1) "預設範圍只含開發資料夾，下載與 OneDrive 裡的不掃（$($dfRoots -join ', ')；略過 $(@($dfr.Skipped).Count)）"
        $scR = Join-Path $work 'scope-root'
        foreach ($n in 'Downloads\dlrepo', 'Desktop\dkrepo', 'OneDrive\odrepo', 'OneDrive - Contoso\odcrepo') { $d = Join-Path $scR $n; New-Item -ItemType Directory -Path $d -Force | Out-Null; G -C $d -c init.defaultBranch=main init -q | Out-Null }
        New-Item -ItemType Directory -Path (Join-Path $scR 'ok') | Out-Null; New-TestRepo 'okrepo' -Root (Join-Path $scR 'ok') -NoRemote | Out-Null
        $scS = Join-Path $work 'gp-session-scope'
        $scOut = Run 'scan-git-projects.ps1' @('-SessionDir', $scS, '-Roots', $scR, '-RecentDays', '0')
        $scJ = Read-PccJson (Join-Path $scS 'git-projects.json')
        Assert ((@($scJ.repos | ForEach-Object { Split-Path $_.MainPath -Leaf }) -join ',') -eq 'okrepo' -and @($scJ.scope.excludedNames) -contains 'Downloads') "-Roots 底下的 Downloads、Desktop、OneDrive、OneDrive - 公司名 也不進入（$(@($scJ.repos | ForEach-Object MainPath) -join ', ')）"
        [IO.File]::WriteAllText($nrCfg, $nrBase)
        New-Item -ItemType Directory -Path (Join-Path $nrRepo '.git\objects\info') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $nrRepo '.git\objects\info\alternates'), "//srv/share/objects`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'alternates') '預檢找出 objects/info/alternates'
        Remove-Item -LiteralPath (Join-Path $nrRepo '.git\objects\info\alternates')
        New-Item -ItemType Directory -Path (Join-Path $nrRepo '.git\worktrees\far') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $nrRepo '.git\worktrees\far\gitdir'), "//srv/share/far/.git`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'worktrees/far/gitdir') '預檢找出位在網路上的其他 worktree 紀錄'
        Remove-Item -LiteralPath (Join-Path $nrRepo '.git\worktrees') -Recurse -Force
        [IO.File]::WriteAllText((Join-Path $nrRepo '.gitmodules'), "[submodule ""m""]`n`tpath = mod`n`turl = x`n")
        New-Item -ItemType Directory -Path (Join-Path $nrRepo 'mod') | Out-Null
        [IO.File]::WriteAllText((Join-Path $nrRepo 'mod\.git'), "gitdir: //srv/share/m.git`n")
        Assert ((@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ') -match 'submodule \.git \(mod\) line 1') "預檢找出子模組 .git 檔指到網路（$(@(Get-PccGitNetworkRisk -Path $nrRepo) -join ' ')）"
        $nrG = Invoke-PccGit -Repo $nrRepo -Arguments @('status')
        Assert ($nrG.Code -ne 0 -and $nrG.Err -match '^network-path') "Invoke-PccGit 遇到網路路徑時不執行 git（$($nrG.Err)）"
        # remove-worktree、-Prune、clean-project-artifacts 也先預檢
        $nwRepo = New-TestRepo 'netwt' -Root $gRoot2 -Files @{ 'package.json' = '{}'; '.gitignore' = "node_modules/`n" }
        New-Item -ItemType Directory -Path (Join-Path $nwRepo 'node_modules\a') -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $nwRepo 'node_modules\a\i.js'), 'x')
        $nwWt = Join-Path $gRoot2 'netwt-wt'; G -C $nwRepo worktree add -q -b nwt $nwWt | Out-Null
        [IO.File]::AppendAllText((Join-Path $nwRepo '.git\config'), "[core]`n`texcludesFile = $(& $toUnc2 (Join-Path $work 'nope-excludes'))`n")
        $rwNet = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Path', $nwWt, '-Apply')
        Assert ((Test-Path -LiteralPath $nwWt) -and $rwNet -match 'config line \d+') "remove-worktree 遇到網路路徑時拒絕且不執行 git（$($rwNet.Trim() -replace '\s+', ' ')）"
        $prNet = Run 'remove-worktree.ps1' @('-SessionDir', $rgSession, '-Repo', $nwRepo, '-Prune', '-Apply')
        Assert ($prNet -match 'config line \d+') "-Prune 遇到網路路徑時拒絕（$($prNet.Trim() -replace '\s+', ' ')）"
        $caNet = Run 'clean-project-artifacts.ps1' @('-SessionDir', $rgSession, '-Path', (Join-Path $nwRepo 'node_modules'), '-Apply')
        Assert ((Test-Path -LiteralPath (Join-Path $nwRepo 'node_modules\a\i.js')) -and $caNet -match 'config line \d+') "clean-project-artifacts 遇到網路路徑時不刪（$($caNet.Trim() -replace '\s+', ' ')）"
        foreach ($k in $gitEnv.Keys) { Remove-Item "env:$k" -ErrorAction SilentlyContinue }
    } else { Write-Host '  （略過：這台電腦沒有 git）' }

    Write-Host '== scan-app-data：依通則找快取、舊版本與大型資料 =='
    $fp = Join-Path $work 'fakeprofile'
    $fL = Join-Path $fp 'AppData\Local'; $fR = Join-Path $fp 'AppData\Roaming'; $fT = Join-Path $work 'faketemp'
    function New-FakeFile([string]$Path, [int]$Bytes = 1024, [int]$AgeDays = 0) {
        New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
        [IO.File]::WriteAllBytes($Path, (New-Object byte[] $Bytes))
        if ($AgeDays) { (Get-Item -LiteralPath $Path).LastWriteTime = (Get-Date).AddDays(-$AgeDays) }
    }
    New-FakeFile (Join-Path $fL 'FakeChat\Code Cache\js\a.bin') 4096
    New-FakeFile (Join-Path $fL 'FakeChat\User Data\notes.db') 100
    New-FakeFile (Join-Path $fL 'Microsoft\Edge\Cache\b.bin') 4096
    New-FakeFile (Join-Path $fR 'JetBrains\IntelliJIdea2024.1\options\a.xml') 2048 400
    New-FakeFile (Join-Path $fR 'JetBrains\IntelliJIdea2026.3\options\a.xml') 2048
    New-FakeFile (Join-Path $fL 'ms-playwright\chromium-1091\chrome.dll') 2048 400
    New-FakeFile (Join-Path $fL 'ms-playwright\chromium-1140\chrome.dll') 2048
    New-FakeFile (Join-Path $fL 'FakeTool\tool-1.2.0\recent.txt') 2048
    New-FakeFile (Join-Path $fL 'FakeTool\tool-1.3.0\a.txt') 2048
    New-FakeFile (Join-Path $fL 'FakeVer\1.9.0\a.txt') 2048 400
    New-FakeFile (Join-Path $fL 'FakeVer\13.0.1\a.txt') 2048
    New-FakeFile (Join-Path $fp '.cache\pip\http\c.bin') 2048
    New-Item -ItemType Directory -Path $fT -Force | Out-Null
    $saved = @{}; foreach ($k in 'USERPROFILE', 'LOCALAPPDATA', 'APPDATA', 'TEMP', 'TMP') { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
    try {
        $env:USERPROFILE = $fp; $env:LOCALAPPDATA = $fL; $env:APPDATA = $fR; $env:TEMP = $fT; $env:TMP = $fT
        $adSession = Join-Path $work 'ad-session'
        $adOut = Run 'scan-app-data.ps1' @('-SessionDir', $adSession, '-MinCacheMB', '0', '-MinOldVersionMB', '0')
    } finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
    $ad = Read-PccJson (Join-Path $adSession 'app-data.json')
    Assert ($null -ne $ad) "產生 app-data.json（輸出：$($adOut.Trim() -replace '\s+', ' ')）"
    $cacheLeaves = @($ad.caches | ForEach-Object { $_.Display })
    $cc = @($ad.caches | Where-Object { $_.Display -like '*FakeChat\Code Cache' })
    Assert ($cc.Count -eq 1 -and $cc[0].Risk -eq 'A' -and $cc[0].App -eq 'FakeChat') "瀏覽器核心快取名稱列為 A 類並找出所屬程式（$($cacheLeaves -join ' | ')）"
    Assert (@($ad.caches | Where-Object { $_.Display -like '*User Data*' -or $_.Display -like '*\Microsoft\*' }).Count -eq 0) '不列出使用者資料與 Microsoft 資料夾'
    Assert (@($ad.caches | Where-Object { $_.Rule -eq 'dot-cache' -and $_.App -eq 'pip' }).Count -eq 1) '.cache 底下的工具快取列為 B 類'
    $ovNames = @($ad.oldVersions | ForEach-Object { Split-Path $_.Path -Leaf })
    Assert ($ovNames -contains 'IntelliJIdea2024.1' -and $ovNames -contains 'chromium-1091') "很久沒動的舊版本被列出（$($ovNames -join ', ')）"
    Assert ($ovNames -notcontains 'IntelliJIdea2026.3' -and $ovNames -notcontains 'chromium-1140' -and $ovNames -notcontains 'tool-1.2.0') '最新版本與最近還有變動的舊版本不列'
    $fv = @($ad.oldVersions | Where-Object { $_.Path -like '*\FakeVer\*' })
    Assert ($fv.Count -eq 1 -and (Split-Path $fv[0].Path -Leaf) -eq '1.9.0' -and $fv[0].NewestVersion -eq '13.0.1') "建議 4：純數字版本號依數值比較（13.0.1 比 1.9.0 新）（$(@($fv | ForEach-Object { "$($_.Version)->$($_.NewestVersion)" }) -join ', ')）"
    Assert (@($ad.oldVersions | Where-Object { (Split-Path $_.Path -Leaf) -eq 'chromium-1091' -and $_.Hint -match 'playwright' }).Count -eq 1) '已知程式附上官方清理方式（Playwright）'
    Assert (@($ad.oldVersions | Where-Object { (Split-Path $_.Path -Leaf) -eq 'IntelliJIdea2024.1' -and $_.Hint -match 'Leftover' }).Count -eq 1) '已知程式附上官方清理方式（JetBrains）'
    Assert (@($ad.caches + $ad.oldVersions + $ad.largeData | Where-Object { $_.Risk -notin 'A', 'B' }).Count -eq 0) '通則找到的項目只有 A、B 類'

    Write-Host '== 查快取位置的外部指令不會在專案資料夾觸發下載 =='
    # 只取出腳本裡的兩個查詢函式來測，不執行整支腳本
    $ctAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'scan-cleanup-targets.ps1'), [ref]$null, [ref]$null)
    foreach ($fn in $ctAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -like '*-PccToolQuery' }, $false)) { . ([scriptblock]::Create($fn.Extent.Text)) }
    $proj = Join-Path $work 'proj-with-toolchain'; New-Item -ItemType Directory -Path $proj | Out-Null
    [IO.File]::WriteAllText((Join-Path $proj 'go.mod'), "module example.com/x`n`ngo 1.99.0`n")
    [IO.File]::WriteAllText((Join-Path $proj 'package.json'), '{ "name": "x", "packageManager": "pnpm@99.0.0" }')
    $fakeBin = Join-Path $work 'fakebin'; New-Item -ItemType Directory -Path $fakeBin | Out-Null
    [IO.File]::WriteAllText((Join-Path $fakeBin 'pcc-fake-tool.cmd'), "@echo off`r`necho GOTOOLCHAIN=%GOTOOLCHAIN% COREPACK_ENABLE_NETWORK=%COREPACK_ENABLE_NETWORK%`r`necho %CD%`r`n")
    $oldPath = $env:Path; $oldProxy = $env:GOPROXY; $oldCwd = [Environment]::CurrentDirectory
    # 子程序繼承的是程序的工作目錄（不是 PowerShell 的目前位置），兩個都切到專案資料夾，模擬在專案裡執行掃描
    Push-Location $proj; [Environment]::CurrentDirectory = $proj
    try {
        $env:Path = "$fakeBin;$env:Path"
        $fq = Start-PccToolQuery 'pcc-fake-tool' @()
        $fqPath = Get-PccToolQuery $fq
        Assert ($fqPath -and $fqPath.TrimEnd('\') -eq $env:SystemRoot.TrimEnd('\')) "查詢指令不在目前的專案資料夾執行（實際：$fqPath）"
        Assert ($fq.Out.Result -match 'GOTOOLCHAIN=local' -and $fq.Out.Result -match 'COREPACK_ENABLE_NETWORK=0') '查詢指令關閉 Go 工具鏈與 Corepack 的自動下載'
        if (Get-Command go -CommandType Application -ErrorAction SilentlyContinue) {
            # GOPROXY=off：萬一真的要下載也只會失敗，不會真的下載
            $env:GOPROXY = 'off'
            $gq = Start-PccToolQuery 'go' @('env', 'GOCACHE')
            $gPath = Get-PccToolQuery $gq
            $gErr = if ($gq) { $gq.Err.Result } else { '' }
            Assert ($gPath -and $gErr -notmatch 'download|toolchain') "go.mod 指定較新的 go 版本時不會嘗試下載工具鏈（stderr：$($gErr.Trim())）"
        } else { Write-Host '  （略過：這台電腦沒有 go）' }
    } finally { Pop-Location; [Environment]::CurrentDirectory = $oldCwd; $env:Path = $oldPath; $env:GOPROXY = $oldProxy }

    Write-Host '== health-check：效能設定 =='
    $hcSession = Join-Path $work 'hc-session'
    Run 'health-check.ps1' @('-SessionDir', $hcSession, '-CpuSamples', '1', '-EventDays', '1') | Out-Null
    $hc = Read-PccJson (Join-Path $hcSession 'health.json')
    $ids = @($hc.performanceSettings | ForEach-Object { $_.Id })
    Assert ((@('power-plan', 'storage-sense', 'third-party-services', 'ssd-trim', 'optimize-schedule', 'background-apps') | Where-Object { $ids -notcontains $_ }).Count -eq 0) "效能設定六項都有（$($ids -join ', ')）"
    Assert (@($hc.performanceSettings | Where-Object { -not $_.Advice -or $_.Status -notin 'ok', 'notice', 'unknown' }).Count -eq 0) '每一項都有白話建議與狀態'
    Assert (@($hc.findings | Where-Object { $_.Severity -notin 'critical', 'warn', 'info' }).Count -eq 0) 'findings 嚴重度合法'

    Write-Host '== scan-memory：洩漏與孤兒偵測（只結束測試自己建立的程序） =='
    $memCode = @(Get-Content -LiteralPath (Join-Path $scripts 'scan-memory.ps1') -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*#' } | ForEach-Object { $_ -replace "'[^']*'", "''" -replace '"[^"]*"', '""' })
    $memHits = @($memCode | Where-Object { $_ -match $danger -or $_ -match '\.Kill\(|Stop-Process|taskkill|Set-Content|Out-File|Add-Content' })
    Assert ($memHits.Count -eq 0) "scan-memory.ps1 沒有結束程序、刪除或寫檔的指令（$($memHits -join ' | ')）"
    $marker = 'pcc-mem-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    # 以 Handle 持續增加模擬洩漏：不吃記憶體（測試機可能已經很吃緊），而且在掃描前置作業花多久都會一直成長（上限約 5 分鐘）
    $leakCmd = "`$l = New-Object System.Collections.ArrayList; for (`$i = 0; `$i -lt 3000; `$i++) { for (`$j = 0; `$j -lt 10; `$j++) { [void]`$l.Add((New-Object System.Threading.ManualResetEvent `$false)) }; Start-Sleep -Milliseconds 100 } # $marker-leak"
    $orphanPidFile = Join-Path $work 'orphan-pid.txt'
    # 孤兒程序的命令列放進各種寫法的使用者資料夾與假的 token，驗證 memory.json 會遮蔽
    $up = $env:USERPROFILE
    $upSlash = $up -replace '\\', '/'
    $upMsys = '/' + $up.Substring(0, 1).ToLower() + ($up.Substring(2) -replace '\\', '/')
    $upShort = try { (New-Object -ComObject Scripting.FileSystemObject).GetFolder($up).ShortPath } catch { $up }
    $fakeSecret = 'pccsecret' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    $orphanCmd = "Start-Sleep 120 # $upSlash/pa $upMsys/pb $upShort\pc --token=$fakeSecret $marker-orphan"
    $parentCmd = "`$c = Start-Process -FilePath '$ps' -ArgumentList '-NoProfile', '-Command', '$orphanCmd' -WindowStyle Hidden -PassThru; [IO.File]::WriteAllText('$orphanPidFile', [string]`$c.Id)"
    # 假的 cargo.exe（只會等待 120 秒的小程式）在父程序結束後自成根應用，驗證開發工具也會附「可能有人在用」
    $csc = @("$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe", "$env:WINDIR\Microsoft.NET\Framework\v4.0.30319\csc.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    $fakeCargo = $null; $cargoPidFile = Join-Path $work 'cargo-pid.txt'; $cargoPid = $null
    if ($csc) {
        $fakeDir = Join-Path $work 'fake-tool'; New-Item -ItemType Directory -Path $fakeDir | Out-Null
        $src = Join-Path $fakeDir 'cargo.cs'
        [IO.File]::WriteAllText($src, 'class P { static void Main() { System.Threading.Thread.Sleep(120000); } }')
        & $csc /nologo /target:exe "/out:$(Join-Path $fakeDir 'cargo.exe')" $src | Out-Null
        if (Test-Path (Join-Path $fakeDir 'cargo.exe')) { $fakeCargo = Join-Path $fakeDir 'cargo.exe' }
    }
    if ($fakeCargo) { $parentCmd += "; `$k = Start-Process -FilePath '$fakeCargo' -ArgumentList '$marker-cargo' -WindowStyle Hidden -PassThru; [IO.File]::WriteAllText('$cargoPidFile', [string]`$k.Id)" }
    $leakProc = $null; $orphanPid = $null
    try {
        $leakProc = Start-Process -FilePath $ps -ArgumentList '-NoProfile', '-Command', $leakCmd -WindowStyle Hidden -PassThru
        $parentProc = Start-Process -FilePath $ps -ArgumentList '-NoProfile', '-Command', $parentCmd -WindowStyle Hidden -PassThru
        $parentProc.WaitForExit(30000) | Out-Null
        if (Test-Path $orphanPidFile) { $orphanPid = [int]([IO.File]::ReadAllText($orphanPidFile).Trim()) }
        if (Test-Path $cargoPidFile) { $cargoPid = [int]([IO.File]::ReadAllText($cargoPidFile).Trim()) }
        Assert ($parentProc.HasExited -and $orphanPid) "測試用的父程序已結束、孤兒子程序已建立（PID $orphanPid）"
        Start-Sleep -Milliseconds 1500
        $memSession = Join-Path $work 'mem-session'
        $memOut = Run 'scan-memory.ps1' @('-SessionDir', $memSession, '-SampleSeconds', '6', '-Top', '1000')
        $mj = Read-PccJson (Join-Path $memSession 'memory.json')
        Assert ($null -ne $mj -and $mj.system.commitLimitBytes -gt 0 -and $mj.system.ramTotalBytes -gt 0) 'memory.json 有系統層數據'
        Assert ($memOut.Length -le 5000) "文字輸出在 5000 字內（$($memOut.Length)）"
        Assert ($memOut -match '^記憶體分析完成') '文字輸出以結論開頭'
        $leakRow = @($mj.growing | Where-Object { $_.Pid -eq $leakProc.Id })
        Assert ($leakRow.Count -eq 1 -and $leakRow[0].HandlesGrowing -and $leakRow[0].HandlesPerMin -gt 0) "偵測到 Handle 持續成長的測試程序（PID $($leakProc.Id)）"
        Assert (@($mj.findings | Where-Object Kind -eq 'leak').Count -eq 1) '有洩漏的結論'
        $orphanRow = @($mj.orphans | Where-Object { $_.Pid -eq $orphanPid })
        Assert ($orphanRow.Count -eq 1 -and $orphanRow[0].Start) "偵測到父程序已結束的測試程序並附啟動時間（PID $orphanPid）"
        Assert (@($mj.findings | Where-Object Kind -eq 'orphans').Count -eq 1) '有孤兒程序的結論'
        Assert (@($mj.findings | Where-Object { $_.Severity -notin 'critical', 'warn', 'info' -or -not $_.Title -or -not $_.Advice -or -not $_.UserAction }).Count -eq 0) '每個結論都有嚴重度、標題、建議與使用者要做的事'
        Assert (@($mj.apps).Count -gt 0 -and @($mj.byName).Count -gt 0) '有依應用程式與依程式名稱的彙總'
        Assert ($null -ne $mj.wsl -and $null -ne $mj.wsl.wslconfig) '有 WSL 區段'
        $memJsonText = [IO.File]::ReadAllText((Join-Path $memSession 'memory.json'))
        Assert (-not $env:USERPROFILE -or $memJsonText.IndexOf($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase) -lt 0) 'memory.json 中的使用者資料夾已換成 %USERPROFILE%'
        # 任何寫法（C:\Users\名稱、C:/Users/名稱、/c/Users/名稱、8.3 短檔名）都不能留下使用者名稱
        $userRe = '(?i)(Users[\\/]+' + [regex]::Escape($env:USERNAME) + '|' + [regex]::Escape($upShort) + ')(?![^\\/"''\s;,)\]}])'
        Assert (-not [regex]::IsMatch($memJsonText, $userRe) -and -not [regex]::IsMatch($memOut, $userRe)) 'memory.json 與文字輸出沒有任何寫法的使用者名稱'
        Assert ($memJsonText -notmatch [regex]::Escape($fakeSecret)) 'memory.json 不含命令列中的 token 值'
        Assert ($orphanRow.Count -eq 1 -and $orphanRow[0].Command -match '%USERPROFILE%/pa' -and $orphanRow[0].Command -match '%USERPROFILE%/pb' -and $orphanRow[0].Command -match '--token=\*\*\*') "孤兒命令列的斜線與 /c/ 形式路徑、token 都已遮蔽（$($orphanRow[0].Command)）"
        if ($fakeCargo) {
            Assert ($cargoPid -and @($mj.orphans | Where-Object { $_.Pid -eq $cargoPid }).Count -eq 1) "假的 cargo.exe 父程序已結束（PID $cargoPid）"
            $cargoApp = @($mj.apps | Where-Object { $_.RootName -eq 'cargo.exe' })
            Assert ($cargoApp.Count -ge 1 -and $cargoApp[0].DevServer -and $cargoApp[0].Caution) 'cargo.exe 自成根應用時標為開發工具並附「可能有人在用」'
        } else { Write-Host '  SKIP  找不到 csc.exe，略過 cargo.exe 根程序測試' }
        # 文字輸出以 finding 為單位截斷：列出的 finding 若有 Caution，「注意」那行一定在
        $outLinesArr = @($memOut -split "`r?`n")
        $missing = @(foreach ($f in @($mj.findings | Where-Object Caution)) {
            $ti = [Array]::FindIndex($outLinesArr, [Predicate[string]] { param($l) $l -match '^\[' -and $l.Contains(($f.Title -replace '\s+', ' ').Substring(0, [math]::Min(30, $f.Title.Length))) })
            if ($ti -lt 0) { continue }
            $j = $ti + 1; $ok = $false
            while ($j -lt $outLinesArr.Count -and $outLinesArr[$j] -match '^  ') { if ($outLinesArr[$j] -match '^  注意：') { $ok = $true }; $j++ }
            if (-not $ok) { $f.Title }
        })
        Assert ($missing.Count -eq 0) "每個列出的結論都保留「注意」（$($missing -join ' | ')）"
        Assert ($mj.lang -eq 'zh-TW') 'memory.json 記錄語言'
        $memEn = Run 'scan-memory.ps1' @('-SessionDir', $memSession, '-SampleSeconds', '0', '-Lang', 'en')
        Assert ($memEn -match '^Memory analysis done' -and $memEn -notmatch '[一-鿿]') '英文輸出沒有中文'
        Assert (-not [regex]::IsMatch($memEn, $userRe)) '英文文字輸出沒有使用者名稱'
        # health-check 會沿用 30 分鐘內的 memory.json，並把記憶體結論併入
        Run 'health-check.ps1' @('-SessionDir', $memSession, '-CpuSamples', '1', '-EventDays', '1') | Out-Null
        $hm = Read-PccJson (Join-Path $memSession 'health.json')
        $memTitles = @((Read-PccJson (Join-Path $memSession 'memory.json')).findings | ForEach-Object Title)
        Assert ($memTitles.Count -eq 0 -or @($hm.findings | Where-Object { $memTitles -contains $_.Title }).Count -eq $memTitles.Count) 'health-check 併入記憶體結論'
        Run 'build-report.ps1' @('-SessionDir', $memSession) | Out-Null
        $mh = [IO.File]::ReadAllText((Join-Path $memSession 'report.html'), [Text.Encoding]::UTF8)
        Assert ($mh -match '記憶體分析' -and $mh -match '父程序已結束的程序') '報告呈現記憶體分析與孤兒程序'
    } finally {
        # 只結束這個測試自己建立的程序，並再次以命令列中的標記確認
        if (-not $cargoPid -and (Test-Path $cargoPidFile)) { $cargoPid = [int]([IO.File]::ReadAllText($cargoPidFile).Trim()) }
        foreach ($tp in @($(if ($leakProc) { $leakProc.Id }), $orphanPid, $cargoPid)) {
            if (-not $tp) { continue }
            $cp = Get-CimInstance Win32_Process -Filter "ProcessId=$tp" -ErrorAction SilentlyContinue
            if ($cp -and "$($cp.CommandLine)" -like "*$marker*") { Stop-Process -Id $tp -Force -ErrorAction SilentlyContinue }
        }
    }
    Assert (-not (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)" -like "*$marker*" -and "$($_.CommandLine)" -notlike '*Get-CimInstance*' })) '測試建立的程序都已清掉'

    Write-Host '== 報告呈現新的掃描結果 =='
    $repSession = Join-Path $work 'rep-session'; New-Item -ItemType Directory -Path $repSession | Out-Null
    Save-PccJson ([ordered]@{ items = @([ordered]@{ Id = 'windows-old'; Name = 'Windows.old <b>'; Path = 'C:\Windows.old'; Bytes = 5GB; Status = 'ok'; Measure = 'measured'; Risk = 'C'; Method = '設定 > 系統 > 儲存空間'; Note = ''; AdminSteps = '' },
        [ordered]@{ Id = 'winsxs'; Name = 'WinSxS'; Path = 'C:\Windows\WinSxS'; Bytes = $null; Status = 'needs-admin'; Measure = 'reported'; Risk = 'C'; Method = 'DISM'; Note = ''; AdminSteps = 'Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore' }) }) (Join-Path $repSession 'system-items.json')
    Save-PccJson ([ordered]@{ count = 1; apps = @([ordered]@{ Name = 'Fake Game'; Publisher = 'Fake Co'; Version = '1'; InstallDate = '2024-01-02'; EstimatedBytes = $null; FolderBytes = 3GB; LastUsed = [ordered]@{ date = '2025-05-05'; source = 'UserAssist'; runs = 3 }; SharesFolderWith = @(); InsideFolderOf = 'Launcher' }) }) (Join-Path $repSession 'installed-apps.json')
    Save-PccJson ([ordered]@{ largeFiles = @([ordered]@{ Path = 'C:\pagefile.sys'; Bytes = 8GB; LastWrite = '2026-01-01'; SystemFile = $true }); rootFolders = @([ordered]@{ Parent = 'C:\'; Path = 'C:\Program Files'; LooseFiles = $false; Bytes = 20GB; Files = 10 }); rootTotals = @([ordered]@{ Root = 'C:\'; Bytes = 100GB; UnreadableDirs = 3; Seconds = 12.5 }) }) (Join-Path $repSession 'large-items.json')
    Save-PccJson ([ordered]@{ uptimeHours = 1; findings = @(); performanceSettings = @([ordered]@{ Id = 'storage-sense'; Name = '儲存空間感知'; Value = '未開啟'; Status = 'notice'; Advice = '在設定開啟' }) }) (Join-Path $repSession 'health.json')
    Save-PccJson ([ordered]@{ unusedDays = 90
        caches = @([ordered]@{ Display = 'AppData\Local\FakeChat\Code Cache <i>'; Risk = 'A'; Bytes = 300MB; Method = '關閉程式後清除'; Hint = ''; RunningApps = @('FakeChat') })
        oldVersions = @([ordered]@{ Display = 'AppData\Local\ms-playwright\chromium-1091'; Risk = 'B'; Bytes = 400MB; Method = '有較新的版本'; Hint = 'npx playwright uninstall'; RunningApps = @() })
        largeData = @([ordered]@{ Display = '~\.ollama'; Risk = 'B'; Bytes = 20GB; UnusedShare = 0.5; ContainsListed = $false; Hint = 'ollama rm'; RunningApps = @() }) }) (Join-Path $repSession 'app-data.json')
    Save-PccJson ([ordered]@{ gitFound = $true; scope = [ordered]@{ default = $true; roots = @('D:\src') }; summary = [ordered]@{ repos = 1; worktrees = 2; keep = 1; removable = 1; removableBytes = 1GB; prune = 0; artifactBytes = 500MB }
        repos = @([ordered]@{ Name = 'proj'; MainPath = 'D:\src\proj'; RemoteStatus = 'recorded'; LastFetch = '2026-12-01T10:00:00+08:00'; UnpushedTotal = 2; StashCount = 1; Worktrees = @(
            [ordered]@{ Path = 'D:\src\proj'; IsMain = $true; Branch = 'main'; LastCommit = '2026-01-02T03:04:05+08:00'; Verdict = 'keep-artifacts-ok'; Bytes = 2GB; Reasons = @('unpushed'); ReasonText = @('有提交還沒推送到任何遠端'); Artifacts = @([ordered]@{ Path = 'D:\src\proj\node_modules'; Kind = 'Node.js'; Bytes = 500MB }) },
            [ordered]@{ Path = 'D:\src\proj-feat'; IsMain = $false; Branch = 'feat'; LastCommit = ''; Verdict = 'removable'; Bytes = 1GB; Reasons = @(); ReasonText = @(); Artifacts = @() }) }) }) (Join-Path $repSession 'git-projects.json')
    Run 'build-report.ps1' @('-SessionDir', $repSession) | Out-Null
    $rh = [IO.File]::ReadAllText((Join-Path $repSession 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rh -match '系統層項目' -and $rh -match 'Windows\.old &lt;b&gt;' -and $rh -match 'AnalyzeComponentStore') '報告列出系統層項目（有跳脫）與管理員步驟'
    Assert ($rh -match 'C:\\Program Files' -and $rh -match '讀不到的資料夾 3 個') '報告列出根目錄資料夾大小與讀不到的資料夾數'
    Assert ($rh -match '系統檔，不能直接刪') '報告標出系統檔'
    Assert ($rh -match 'Fake Game' -and $rh -match '重疊' -and $rh -match 'UserAssist') '報告列出已安裝程式、重疊與最後使用來源'
    Assert ($rh -match '效能設定' -and $rh -match '在設定開啟') '報告列出效能設定與建議'
    Assert ($rh -match '依通則找到的項目' -and $rh -match 'Code Cache &lt;i&gt;' -and $rh -match 'playwright uninstall' -and $rh -match '使用中：FakeChat') '報告列出依通則找到的項目（有跳脫）、官方做法與使用中的程式'
    Assert ($rh -match '掃描範圍（預設的開發資料夾' -and $rh -match '<code>D:\\src</code>') '報告列出 git 掃描的範圍'
    Assert ($rh -match 'Git 專案與 worktree' -and $rh -match 'D:\\src\\proj-feat' -and $rh -match '保留，產物可清' -and $rh -match '未推送的提交 2 個' -and $rh -match 'proj\\node_modules' -and $rh -match '依上次 fetch 的紀錄' -and $rh -match '2026-12-01') '報告列出 git 專案、判斷、未推送的提交、產物與遠端紀錄的日期'
    Run 'build-report.ps1' @('-SessionDir', $repSession, '-Lang', 'en') | Out-Null
    $rhEn = [IO.File]::ReadAllText((Join-Path $repSession 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rhEn -match 'System items' -and $rhEn -match 'Installed programs' -and $rhEn -match 'Performance settings') '英文報告也有新章節'
    Assert ($rhEn -match 'Items found by general rules' -and $rhEn -match 'Git repositories and worktrees' -and $rhEn -match 'Keep; artifacts can go') '英文報告也有通則與 git 章節'

    Write-Host '== HTML 報告 =='
    $out = Join-Path $session 'report.html'
    Run 'build-report.ps1' @('-SessionDir', $session) | Out-Null
    Assert (Test-Path $out) '產生 report.html'
    $html = [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8)
    Assert ($html -notmatch '<script>alert') '動作內容有經過 HTML 跳脫'
    Assert ($html -match '&lt;script&gt;alert') '跳脫後的內容仍顯示'
    Assert ($html -match '待決定項目') '包含待決定項目'
    Assert ($html -match '溯源方式' -and $html -match 'actions\.jsonl') '包含溯源章節'
    Assert ($html -match '檔案整理') '包含檔案整理統計'
    Assert ($html -notmatch '<script|<link|src=\"http|href=\"http') '沒有外部資源或腳本'
    $hashRow = [regex]::Match($html, 'actions\.jsonl</code></td><td class="num">[^<]*</td><td>[^<]*</td><td><code>([0-9A-F]{64})</code>')
    Assert ($hashRow.Success -and $hashRow.Groups[1].Value -eq (Get-FileHash (Join-Path $session 'actions.jsonl') -Algorithm SHA256).Hash) '報告中的 SHA256 與實際檔案相符'

    Write-Host '== 英文版（-Lang en） =='
    $enRules = Read-PccJson (Join-Path $repo 'skills\windows-pc-cleanup\assets\organize-rules.en.json')
    Assert ($null -ne $enRules -and $enRules.topics.Count -eq $rules.topics.Count) '英文整理規則是合法 JSON，主題數與中文版相同'
    foreach ($t in $enRules.topics) { try { [void]('x' -match $t.pattern); $ok = $true } catch { $ok = $false }; Assert $ok "英文主題「$($t.name)」的 pattern 是合法正規表示式" }
    $enSession = (Run 'new-session.ps1' @('-Root', (Join-Path $work 'sessions-en'), '-Lang', 'en')).Trim()
    Assert ((Read-PccJson (Join-Path $enSession 'baseline.json')).lang -eq 'en') 'baseline.json 記下 lang = en'
    # 沒有 -Lang 也沒有 PCC_LANG 時，沿用工作階段記錄的語言
    $env:PCC_LANG = $null
    try { $enLogOut = Run 'log-action.ps1' @('-SessionDir', $enSession, '-Category', 'Test', '-Action', 'Pending item', '-Result', 'pending') }
    finally { $env:PCC_LANG = 'zh-TW' }
    Assert ($enLogOut -notmatch '[\u4e00-\u9fff]') "未指定語言時沿用 baseline 的 en（輸出：$($enLogOut.Trim())）"
    $dlEn = Join-Path $work 'DownloadsEn'; New-Item -ItemType Directory -Path $dlEn | Out-Null
    'hw' | Set-Content (Join-Path $dlEn 'HW1_answer.pdf'); 'img' | Set-Content (Join-Path $dlEn 'photo.png')
    'secret' | Set-Content (Join-Path $dlEn 'openai-recovery-codes.txt'); 'x' | Set-Content (Join-Path $dlEn 'random-file.pdf')
    New-Item -ItemType Directory -Path (Join-Path $dlEn 'proj') | Out-Null; 'n' | Set-Content (Join-Path $dlEn 'proj\readme.txt')
    $enPlanOut = Run 'organize-plan.ps1' @('-SessionDir', $enSession, '-Root', $dlEn, '-MinAgeMinutes', '0', '-Lang', 'en')
    Assert ($enPlanOut -notmatch '[\u4e00-\u9fff]') '英文計畫輸出沒有中文'
    $enPlan = @(Import-Csv (Get-ChildItem $enSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName)
    $enBy = @{}; foreach ($p in $enPlan) { $enBy[(Split-Path $p.Source -Leaf)] = $p }
    Assert ($enBy['HW1_answer.pdf'].Dest -like '*\Documents\Coursework\*') '作業分到 Documents\Coursework'
    Assert ($enBy['random-file.pdf'].Dest -like '*\Documents\Unsorted\*') '無法判斷的文件分到 Documents\Unsorted'
    Assert ($enBy['photo.png'].Dest -like '*\Images\*') '圖片分到 Images'
    Assert ($enBy['openai-recovery-codes.txt'].Dest -like '*\Personal IDs and Secrets\*') '敏感檔集中到 Personal IDs and Secrets'
    Assert ($enBy['proj'].Dest -like '*\Folders\proj') '子資料夾集中到 Folders'
    $enApplyOut = Run 'organize-apply.ps1' @('-SessionDir', $enSession, '-Plan', (Get-ChildItem $enSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName, '-QuarantineDir', (Join-Path $work 'q-en'), '-Apply', '-Lang', 'en')
    Assert ($enApplyOut -notmatch '[\u4e00-\u9fff]') '英文執行輸出沒有中文'
    Assert (Test-Path (Join-Path $dlEn '_organize-logs\organize-undo.ps1')) '英文規則的紀錄資料夾是 _organize-logs'
    # 新舊兩種資源回收筒標記都要被認得（舊標記用字元碼組出，避免依賴檔案編碼）
    $legacyMarker = '(' + -join ([char[]](0x8CC7, 0x6E90, 0x56DE, 0x6536, 0x7B52)) + ')'
    Assert ($script:PccRecycleMarkers -contains $legacyMarker -and $script:PccRecycleMarkers -contains '(RecycleBin)') 'common.ps1 同時認得新舊標記'
    $binLog = Join-Path $work 'bin-log.csv'
    @([pscustomobject]@{ Source = 'C:\x\a.txt'; Action = 'Recycle'; Final = '(RecycleBin)'; Status = 'OK'; Reason = '' },
      [pscustomobject]@{ Source = 'C:\x\b.txt'; Action = 'Recycle'; Final = $legacyMarker; Status = 'OK'; Reason = '' }) | Export-Csv -LiteralPath $binLog -NoTypeInformation -Encoding UTF8
    $binOut = Run 'organize-undo.ps1' @('-Log', $binLog, '-Lang', 'en')
    Assert ($binOut -match '0 entries can be restored; 2 more are in the Recycle Bin') "undo 認得新舊標記且輸出英文（輸出：$($binOut.Trim())）"

    Write-Host '== 換語言重新整理不會搬走另一種語言的分類與紀錄 =='
    $mix = Join-Path $work 'mix'; New-Item -ItemType Directory -Path $mix | Out-Null
    'hw' | Set-Content (Join-Path $mix 'HW2.pdf'); 'img' | Set-Content (Join-Path $mix 'pic.png')
    $mixSession = Join-Path $work 'mix-session'
    Run 'organize-plan.ps1' @('-SessionDir', $mixSession, '-Root', $mix, '-MinAgeMinutes', '0', '-Lang', 'zh-TW') | Out-Null
    $mixPlan = (Get-ChildItem $mixSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName
    Run 'organize-apply.ps1' @('-SessionDir', $mixSession, '-Plan', $mixPlan, '-QuarantineDir', (Join-Path $work 'mix-q'), '-Apply', '-Lang', 'zh-TW') | Out-Null
    # 自訂名稱的紀錄資料夾（裡面有還原腳本）也不能被搬走
    $custom = Join-Path $mix 'my-logs'; New-Item -ItemType Directory -Path $custom | Out-Null
    'x' | Set-Content (Join-Path $custom 'organize-undo.ps1')
    New-Item -ItemType Directory -Path (Join-Path $mix 'random-folder') | Out-Null
    # 桌面版建議的隔離資料夾 <root>\_quarantine 也不能被搬走
    New-Item -ItemType Directory -Path (Join-Path $mix '_quarantine') | Out-Null
    $topBefore = @(Get-ChildItem $mix -Directory | ForEach-Object Name)
    Run 'organize-plan.ps1' @('-SessionDir', $mixSession, '-Root', $mix, '-MinAgeMinutes', '0', '-Lang', 'en') | Out-Null
    $mixPlan2 = @(Get-ChildItem $mixSession -Filter 'organize-plan-*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1)[0].FullName
    $moved = @(Import-Csv $mixPlan2 | ForEach-Object { Split-Path $_.Source -Leaf })
    Assert ($moved.Count -eq 1 -and $moved[0] -eq 'random-folder') "英文重新整理只搬一般子資料夾（第一次整理後的資料夾：$($topBefore -join ', ')；計畫：$($moved -join ', ')）"
    $enOut = Join-Path $enSession 'report.html'
    Run 'build-report.ps1' @('-SessionDir', $enSession, '-Lang', 'en') | Out-Null
    $enHtml = [IO.File]::ReadAllText($enOut, [Text.Encoding]::UTF8)
    Assert ($enHtml -match '<html lang="en">' -and $enHtml -match 'PC Cleanup and Health Report') '英文報告的語言與標題'
    Assert ($enHtml -match '7\. Traceability' -and $enHtml -notmatch '溯源方式') '英文報告的章節是英文'
    Assert ($enHtml -match '5\. File organization') '英文報告包含檔案整理統計'
}
finally {
    # 用不跟進 junction 的刪除，測試留下的連結就算沒移除也不會刪到目標
    try { Remove-PccTree -Path $work } catch { Write-Host "  （暫存資料夾沒有完全刪除：$($_.Exception.Message)）" }
}
Write-Host ''
Write-Host "通過 $script:passes、失敗 $script:failures"
if ($script:failures -gt 0) { exit 1 }
