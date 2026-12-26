# 不依賴 Pester 的測試，Windows PowerShell 5.1 與 PowerShell 7 都能跑。
# 所有測試都在暫存資料夾中進行，不會動到使用者的檔案。
$ErrorActionPreference = 'Stop'
# 既有測試比對中文輸出，固定用 zh-TW；英文版另有一段測試（子程序會繼承這個環境變數）
$env:PCC_LANG = 'zh-TW'
$repo = Split-Path $PSScriptRoot -Parent
$scripts = Join-Path $repo 'skills\pc-cleanup\scripts\windows'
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
# 和桌面版（app/src-tauri/src/scripts.rs 的 build_command）相同的方式執行腳本並取得結束代碼：用 -File 執行時結束代碼一律是 0，
# 抓不到「外部指令殘留的 $LASTEXITCODE 變成腳本的結束代碼」。$argText 是直接接在腳本後面的參數文字
function RunWrapped([string]$name, [string]$argText) {
    $ErrorActionPreference = 'Continue'
    $cmd = "`$ProgressPreference='SilentlyContinue'; `$global:LASTEXITCODE=0; & '" + (Join-Path $scripts $name).Replace("'", "''") + "' $argText *>&1 | ForEach-Object { if (`$_ -is [System.Management.Automation.ErrorRecord]) { 'ERROR: ' + `$_.ToString() } else { `$_ | Out-String -Width 300 -Stream } }; exit `$global:LASTEXITCODE"
    $o = & $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))) 2>&1 | Out-String
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = $o }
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
    $rules = Read-PccJson (Join-Path $repo 'skills\pc-cleanup\assets\organize-rules.default.json')
    Assert ($null -ne $rules -and $rules.topics.Count -gt 0) '預設整理規則是合法 JSON'
    foreach ($t in $rules.topics) { try { [void]('x' -match $t.pattern); $ok = $true } catch { $ok = $false }; Assert $ok "主題「$($t.name)」的 pattern 是合法正規表示式" }

    Write-Host '== 外部程式的結束代碼不會變成腳本的結束代碼 =='
    # 直接執行外部程式（程式名稱、完整路徑的 .exe、或不是 script block 的 & $變數）的腳本，必須在最後一次執行之後把 $global:LASTEXITCODE 設回 0；
    # 否則指令失敗（例如 Docker 沒有啟動）時，腳本正常跑完也會被桌面版判成失敗。改用 Process 物件執行的不受影響
    $nativeFound = 0
    foreach ($f in Get-ChildItem $scripts -Filter *.ps1) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
        # 只走訪語法樹一次（大型腳本的節點很多，每種節點各走一次會很慢）
        $nodes = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -or $n -is [System.Management.Automation.Language.AssignmentStatementAst] -or $n -is [System.Management.Automation.Language.ParameterAst] -or $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $local = @{ Msg = $true }; $blocks = @{}
        foreach ($n in $nodes) {
            if ($n -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $local[$n.Name] = $true }
            elseif ($n -is [System.Management.Automation.Language.AssignmentStatementAst]) { if ($n.Right.Extent.Text.StartsWith('{')) { $blocks[$n.Left.Extent.Text] = $true } }
            elseif ($n -is [System.Management.Automation.Language.ParameterAst] -and $n.Extent.Text -match '^\[scriptblock\]') { $blocks[$n.Name.Extent.Text] = $true }
        }
        $native = @(foreach ($n in $nodes) {
            if ($n -isnot [System.Management.Automation.Language.CommandAst]) { continue }
            $first = $n.CommandElements[0]; $cn = $n.GetCommandName()
            $isNative = if ($first -is [System.Management.Automation.Language.VariableExpressionAst]) { -not $blocks.ContainsKey($first.Extent.Text) }
                elseif ($cn) { $cn -match '\.(exe|cmd|bat|com)$' -or ($cn -notmatch '-' -and -not $local.ContainsKey($cn) -and -not (Test-Path -LiteralPath "Alias:\$cn")) }
                else { $first.Extent.Text -notmatch '\.ps1"?$' }
            if ($isNative) { $n }
        })
        if (-not $native.Count) { continue }
        $nativeFound++
        $lastNative = ($native | ForEach-Object { $_.Extent.EndOffset } | Measure-Object -Maximum).Maximum
        $reset = @($ast.EndBlock.Statements | Where-Object { $_.Extent.StartOffset -gt $lastNative -and $_.Extent.Text -match '^\$global:LASTEXITCODE\s*=\s*0$' }).Count
        Assert ($reset -ge 1) "$($f.Name) 直接執行外部程式（$(@($native | ForEach-Object { ($_.Extent.Text -split '\s')[0..1] -join ' ' } | Select-Object -Unique) -join '、')），最後有重設 LASTEXITCODE"
    }
    Assert ($nativeFound -ge 2) "上面的檢查確實找得到直接執行外部程式的腳本（$nativeFound 支）"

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
    # Windows PowerShell 5.1 的 Export-Csv 預設會在第一行寫 #TYPE；計畫與紀錄 CSV 的第一行必須是欄位列，其他工具才能直接讀
    $planHead = "$(@(Get-Content -LiteralPath $planFile -TotalCount 1 -Encoding UTF8)[0])"
    Assert ($planHead -notmatch '#TYPE' -and $planHead -match '^"?Source"?,"?Action"?,"?Dest"?,') "計畫 CSV 的第一行是欄位列，沒有 #TYPE（$planHead）"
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
    $logHead = "$(@(Get-Content -LiteralPath $logFile -TotalCount 1 -Encoding UTF8)[0])"
    Assert ($logHead -notmatch '#TYPE' -and $logHead -match '^"?Source"?,"?Action"?,"?Final"?,"?Status"?,') "紀錄 CSV 的第一行是欄位列，沒有 #TYPE（$logHead）"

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
    # 下面這幾個經由連結或系統管理共用的路徑，可能先被「只能整理本機固定磁碟上的資料夾」的檢查擋下（連結讀不到或是 UNC），也算拒絕
    # 另外直接檢查 Get-PccTargetUnsafeReason：解析連結後的實際位置（AppData、ProgramData）仍會被判為不適合整理
    if (Get-PccFinalPath $das) {
        Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $das)) -match '不建議整理|只能整理本機固定磁碟上的資料夾') '拒絕經由 Documents and Settings 的 AppData'
        Assert ([bool](Get-PccTargetUnsafeReason $das 'Organize')) 'Get-PccTargetUnsafeReason 拒絕經由 Documents and Settings 的 AppData'
    }
    else { Write-Host '  SKIP  沒有 Documents and Settings 相容性連結' }
    $allUsers = Join-Path (Split-Path $env:USERPROFILE -Parent) 'All Users'
    if (Get-PccFinalPath $allUsers) {
        Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $allUsers)) -match '不建議整理|只能整理本機固定磁碟上的資料夾') '拒絕 All Users（實際是 ProgramData）'
        Assert ([bool](Get-PccTargetUnsafeReason $allUsers 'Organize')) 'Get-PccTargetUnsafeReason 拒絕 All Users（實際是 ProgramData）'
    }
    else { Write-Host '  SKIP  沒有 All Users 相容性連結' }
    $defAppData = Join-Path (Split-Path $env:USERPROFILE -Parent) 'Default\AppData'
    if (Test-Path -LiteralPath $defAppData) { Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $defAppData)) -match '不建議整理') '拒絕預設使用者設定檔' }
    $adminShare = '\\localhost\' + $env:SystemDrive.TrimEnd(':') + '$\Users\' + $env:USERNAME + '\AppData'
    if (Get-PccFinalPath $adminShare) {
        Assert ((Run 'organize-plan.ps1' @('-SessionDir', $session, '-Root', $adminShare)) -match '不建議整理|只能整理本機固定磁碟上的資料夾') '拒絕經由本機系統管理共用的 AppData'
        Assert ([bool](Get-PccTargetUnsafeReason $adminShare 'Organize')) 'Get-PccTargetUnsafeReason 拒絕經由本機系統管理共用的 AppData'
    }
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

    Write-Host '== SHA256 不依賴 Get-FileHash =='
    # 預期值是 FIPS 180 公開的測試向量：空字串、abc、一百萬個 a（大於讀檔的緩衝區）
    $hashDir = Join-Path $work 'hash'; New-Item -ItemType Directory -Path $hashDir | Out-Null
    $enc = [Text.Encoding]::ASCII
    [IO.File]::WriteAllBytes((Join-Path $hashDir 'empty.bin'), (New-Object byte[] 0))
    [IO.File]::WriteAllBytes((Join-Path $hashDir '測試 [1] 檔案.txt'), $enc.GetBytes('abc'))
    [IO.File]::WriteAllBytes((Join-Path $hashDir 'million-a.bin'), $enc.GetBytes('a' * 1000000))
    foreach ($v in @(@('empty.bin', 'E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855'), @('測試 [1] 檔案.txt', 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'), @('million-a.bin', 'CDC76E5C9914FB9281A1C7E284D73E67F1809A48A497200E046D39CCC7112CD0'))) {
        $got = Get-PccFileSha256 -LiteralPath (Join-Path $hashDir $v[0])
        Assert ($got -ceq $v[1]) "$($v[0]) 的 SHA256 正確（$got）"
    }
    # 其他程式以寫入模式開著（允許共用）的檔案：預設讀不到（和 Get-FileHash 相同），-Share ReadWrite 才讀得到。
    # 獨佔鎖定的檔案讀不到：不回傳值、寫出一筆錯誤，加 -ErrorAction Stop 時丟出例外並帶原因
    $hFile = Join-Path $hashDir 'million-a.bin'
    $hw = [IO.File]::Open($hFile, 'Open', 'ReadWrite', 'ReadWrite')
    try { $got = Get-PccFileSha256 -LiteralPath $hFile -Share ReadWrite; $gotDef = Get-PccFileSha256 -LiteralPath $hFile -ErrorAction SilentlyContinue } finally { $hw.Close() }
    Assert ($got -like 'CDC76E5C*' -and $null -eq $gotDef) '其他程式以寫入模式開著（允許共用）的檔案：-Share ReadWrite 算得出來，預設算讀不到'
    $hw = [IO.File]::Open($hFile, 'Open', 'Read', 'None'); $hErr = $null; $hThrown = ''
    try {
        $got = Get-PccFileSha256 -LiteralPath $hFile -ErrorAction SilentlyContinue -ErrorVariable hErr
        try { Get-PccFileSha256 -LiteralPath $hFile -ErrorAction Stop | Out-Null } catch { $hThrown = $_.Exception.Message }
    } finally { $hw.Close() }
    Assert ($null -eq $got -and @($hErr).Count -ge 1 -and $hThrown -match 'million-a\.bin') "獨佔鎖定的檔案：沒有值、有錯誤；-ErrorAction Stop 時丟出例外（$hThrown）"
    # 讀不到的檔案沒有雜湊，不能互相當成「內容完全相同」。鎖住三個檔案：兩個同大小但內容不同，第三個大小不同（和另一個沒鎖的檔案同大小）。
    # 用只允許刪除／改名的共用模式開檔：雜湊讀不到，但搬移本身會成功，所以執行端如果誤判成相同，檔案真的會被移走
    $lkRoot = Join-Path $work 'locked-dup'; New-Item -ItemType Directory -Path $lkRoot | Out-Null
    foreach ($p in @(@('a.png', 'AAAA'), @('b.pdf', 'BBBB'), @('c.pdf', 'CCCCCC'), @('d.pdf', 'DDDDDD'), @('e.txt', 'same-ok'), @('e (1).txt', 'same-ok'))) { [IO.File]::WriteAllText((Join-Path $lkRoot $p[0]), $p[1]) }
    $lkNames = 'a.png', 'b.pdf', 'c.pdf'
    $lkApply = Join-Path $work 'locked-apply'; New-Item -ItemType Directory -Path $lkApply | Out-Null
    foreach ($n in 'k.txt', 's.txt') { [IO.File]::WriteAllText((Join-Path $lkApply $n), $n) }
    $lkPlan = Join-Path $work 'locked-plan.csv'; $lkQ = Join-Path $work 'locked-q'
    @([pscustomobject]@{ Source = (Join-Path $lkApply 's.txt'); Action = 'Recycle'; Dest = ''; Reason = ''; Category = ''; Keep = (Join-Path $lkApply 'k.txt') }) | Export-Csv -LiteralPath $lkPlan -NoTypeInformation -Encoding UTF8
    $locks = @(foreach ($f in @($lkNames | ForEach-Object { Join-Path $lkRoot $_ }) + @('k.txt', 's.txt' | ForEach-Object { Join-Path $lkApply $_ })) { [IO.File]::Open($f, 'Open', 'ReadWrite', 'Delete') })
    try {
        # 說明是用錯誤寫出的。用 Run 執行時，5.1 會把子行程的錯誤訊息切段、中間插入位置資訊（切在哪裡依腳本路徑長度而定），所以用桌面版的方式執行
        $lkWrap = RunWrapped 'organize-plan.ps1' "-SessionDir '$(Join-Path $work 'locked-s1')' -Root '$lkRoot' -MinAgeMinutes 0"
        $lkWrapEn = RunWrapped 'organize-plan.ps1' "-SessionDir '$(Join-Path $work 'locked-s2')' -Root '$lkRoot' -MinAgeMinutes 0 -Lang en"
        Run 'organize-apply.ps1' @('-SessionDir', (Join-Path $work 'locked-s3'), '-Plan', $lkPlan, '-QuarantineDir', $lkQ, '-Apply') | Out-Null
    } finally { foreach ($l in $locks) { $l.Close() } }
    $lkRows = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath (Join-Path $work 'locked-s1') -Filter 'organize-plan-*.csv')[0].FullName)
    $lkBad = @($lkRows | Where-Object { $lkNames -contains (Split-Path $_.Source -Leaf) -or ($_.Keep -and $lkNames -contains (Split-Path $_.Keep -Leaf)) })
    $lkDup = @($lkRows | Where-Object { $_.Action -eq 'Recycle' })
    Assert ($lkBad.Count -eq 0) "讀不到的檔案不列為重複，也不列入計畫（誤列：$(@($lkBad | ForEach-Object { "$(Split-Path $_.Source -Leaf)=$($_.Action)" }) -join ', ')）"
    Assert ($lkDup.Count -eq 1 -and $lkDup[0].Source -like '*e (1).txt' -and $lkDup[0].Keep -like '*\e.txt' -and @($lkRows | Where-Object { $_.Source -like '*d.pdf' }).Count -eq 1) "讀得到的重複檔仍偵測得到，其他檔案照常整理（$($lkDup.Count) 筆重複）"
    Assert ($lkWrap.Output -match '有 3 個檔案讀不到' -and $lkWrap.Output -notmatch 'a\.png|b\.pdf' -and $lkWrapEn.Output -match '3 files could not be read' -and $lkWrapEn.Output -notmatch 'a\.png|b\.pdf') '輸出說明有幾個檔案讀不到（中英文），不印檔名'
    # 桌面版、CLI 與 MCP 依「ERROR: 」開頭的行數提示結果可能不完整或不正確：讀不到檔案時剛好一行，結束代碼仍是 0
    $lkErr = @($lkWrap.Output -split "`r?`n" | Where-Object { $_ -like 'ERROR: *' })
    Assert ($lkWrap.Code -eq 0 -and $lkErr.Count -eq 1 -and $lkErr[0] -match '有 3 個檔案讀不到') "用桌面版的方式執行：讀不到檔案時有一行錯誤、結束代碼是 0（$($lkErr.Count) 行、結束代碼 $($lkWrap.Code)）"
    $lkLog = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath (Join-Path $work 'locked-s3') -Filter 'organize-log-*.csv')[0].FullName)
    Assert ($lkLog.Count -eq 1 -and $lkLog[0].Status -like 'FAILED*' -and $lkLog[0].Status -match '讀不到檔案' -and (Test-Path -LiteralPath (Join-Path $lkApply 's.txt')) -and -not (Test-Path -LiteralPath (Join-Path $lkQ 's.txt'))) "執行時兩邊的雜湊都讀不到：記為 FAILED，檔案留在原地（$($lkLog[0].Status)）"
    # 其他程式以寫入模式開著、而且允許讀寫與搬移的檔案，內容可能還在變：整理端當成讀不到（和改用 Get-PccFileSha256 之前相同），不能移走
    $wrRoot = Join-Path $work 'writing-dup'; $wrApply = Join-Path $work 'writing-apply'; $wrQ = Join-Path $work 'writing-q'; New-Item -ItemType Directory -Path $wrRoot, $wrApply | Out-Null
    foreach ($n in 'w.txt', 'w (1).txt') { [IO.File]::WriteAllText((Join-Path $wrRoot $n), 'same-ok') }
    foreach ($n in 'k1.txt', 's1.txt', 'k2.txt', 's2.txt') { [IO.File]::WriteAllText((Join-Path $wrApply $n), 'same-ok') }
    $wrPlan = Join-Path $work 'writing-plan.csv'
    @(foreach ($n in 1, 2) { [pscustomobject]@{ Source = (Join-Path $wrApply "s$n.txt"); Action = 'Recycle'; Dest = ''; Reason = ''; Category = ''; Keep = (Join-Path $wrApply "k$n.txt") } }) | Export-Csv -LiteralPath $wrPlan -NoTypeInformation -Encoding UTF8
    # 第 1 組開著的是要移走的那份，第 2 組開著的是保留的那份
    $locks = @(foreach ($f in (Join-Path $wrRoot 'w (1).txt'), (Join-Path $wrApply 's1.txt'), (Join-Path $wrApply 'k2.txt')) { [IO.File]::Open($f, 'Open', 'Write', 'ReadWrite, Delete') })
    try {
        $wrOut = (RunWrapped 'organize-plan.ps1' "-SessionDir '$(Join-Path $work 'writing-s1')' -Root '$wrRoot' -MinAgeMinutes 0").Output
        Run 'organize-apply.ps1' @('-SessionDir', (Join-Path $work 'writing-s2'), '-Plan', $wrPlan, '-QuarantineDir', $wrQ, '-Apply') | Out-Null
    } finally { foreach ($l in $locks) { $l.Close() } }
    $wrRows = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath (Join-Path $work 'writing-s1') -Filter 'organize-plan-*.csv')[0].FullName)
    Assert (@($wrRows | Where-Object { $_.Action -eq 'Recycle' -or $_.Source -like '*w (1).txt' }).Count -eq 0 -and $wrOut -match '有 1 個檔案讀不到') "其他程式以寫入模式開著的檔案不列為重複，也不列入計畫（$(@($wrRows | ForEach-Object { "$(Split-Path $_.Source -Leaf)=$($_.Action)" }) -join ', ')）"
    $wrLog = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath (Join-Path $work 'writing-s2') -Filter 'organize-log-*.csv')[0].FullName)
    Assert ($wrLog.Count -eq 2 -and @($wrLog | Where-Object { $_.Status -like 'FAILED*' }).Count -eq 2 -and (Test-Path -LiteralPath (Join-Path $wrApply 's1.txt')) -and (Test-Path -LiteralPath (Join-Path $wrApply 's2.txt'))) "執行時其中一份正以寫入模式開著：記為 FAILED，檔案留在原地（$(@($wrLog | ForEach-Object { $_.Status.Substring(0, [math]::Min(6, $_.Status.Length)) }) -join ', ')）"
    # Windows PowerShell 5.1 繼承到 PowerShell 7 的模組路徑：用桌面版測試的假模組重現（只有資訊清單），PSModulePath 只設在子行程上
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $fakeMod = Join-Path $work 'fake-modules\Microsoft.PowerShell.Utility'; New-Item -ItemType Directory -Path $fakeMod -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $repo 'app\src-tauri\tests\fixtures\ps7-like-utility.psd1') -Destination (Join-Path $fakeMod 'Microsoft.PowerShell.Utility.psd1')
    $run51 = {
        param([string]$Arguments)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ps51; $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass $Arguments"
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['PSModulePath'] = (Split-Path $fakeMod -Parent) + ';' + (Join-Path (Split-Path $ps51 -Parent) 'Modules')
        $p = [System.Diagnostics.Process]::Start($psi); $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync(); $p.WaitForExit()
        $so.Result + $se.Result
    }
    $probe = & $run51 '-Command "$null = ConvertTo-Json 1; [bool](Get-Command Get-FileHash -ErrorAction SilentlyContinue)"'
    Assert ($probe.Trim() -eq 'False') "前提：這個模組路徑下 Windows PowerShell 5.1 找不到 Get-FileHash（$($probe.Trim())）"
    $hRoot = Join-Path $work 'hash-root'; New-Item -ItemType Directory -Path $hRoot | Out-Null
    'same' | Set-Content (Join-Path $hRoot 'a.txt'); 'same' | Set-Content (Join-Path $hRoot 'a (1).txt'); 'diff' | Set-Content (Join-Path $hRoot 'b.txt')
    $hSession = Join-Path $work 'hash-session'
    $hOut = & $run51 "-File `"$(Join-Path $scripts 'organize-plan.ps1')`" -SessionDir `"$hSession`" -Root `"$hRoot`" -MinAgeMinutes 0 -Lang en"
    $hPlan = @(Get-ChildItem -LiteralPath $hSession -Filter 'organize-plan-*.csv')[0].FullName
    $hDup = @(Import-Csv -LiteralPath $hPlan | Where-Object { $_.Action -eq 'Recycle' })
    Assert ($hDup.Count -eq 1 -and $hDup[0].Source -like '*a (1).txt' -and $hDup[0].Keep -like '*\a.txt' -and $hOut -notmatch 'Get-FileHash|CommandNotFound') "這個環境下仍偵測得到重複檔，沒有找不到指令的錯誤（$($hDup.Count) 筆）"
    $hOut2 = & $run51 "-File `"$(Join-Path $scripts 'organize-apply.ps1')`" -SessionDir `"$hSession`" -Plan `"$hPlan`" -QuarantineDir `"$(Join-Path $work 'hash-q')`" -Apply -Lang en"
    $hLog = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath $hSession -Filter 'organize-log-*.csv')[0].FullName)
    Assert ($hLog.Count -eq 3 -and @($hLog | Where-Object Status -ne 'OK').Count -eq 0) "這個環境下執行計畫全部成功（$(@($hLog | ForEach-Object Status) -join ', ')）$(if ($hOut2 -match 'FAILED') { $hOut2 })"
    # 報告只列出雜湊：工作階段資料夾裡有檔案正以寫入模式開著時也要算得出來
    [IO.File]::WriteAllText((Join-Path $hSession 'live.txt'), 'abc'); $hw = [IO.File]::Open((Join-Path $hSession 'live.txt'), 'Open', 'Write', 'ReadWrite')
    try { $hOut3 = & $run51 "-File `"$(Join-Path $scripts 'build-report.ps1')`" -SessionDir `"$hSession`" -Lang en" } finally { $hw.Close() }
    $hHtml = [IO.File]::ReadAllText((Join-Path $hSession 'report.html'), [Text.Encoding]::UTF8)
    Assert ([regex]::Matches($hHtml, '<td><code>[0-9A-F]{64}</code></td>').Count -ge 3 -and $hHtml -match 'BA7816BF8F01CFEA' -and $hHtml -notmatch '<td><code></code></td>' -and $hOut3 -notmatch 'CommandNotFound') '這個環境下報告裡每個檔案都有 SHA256（包含正以寫入模式開著的檔案）'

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

    Write-Host '== scan-large-items：文字輸出的字數預算 =='
    # 很多長路徑的大型檔案與資料夾：文字輸出要控制在桌面版交給模型的 6000 字以內，而且每一段都留下最大的幾項（不是從最後面截掉）
    $lbRoot = Join-Path $work 'lb'; $lbLong = 'a-long-folder-name-for-the-output-budget-test-'
    foreach ($bi in 1..40) {
        $bd = Join-Path $lbRoot ($lbLong + ('{0:d2}' -f $bi)); New-Item -ItemType Directory -Path $bd -Force | Out-Null
        $fs = [IO.File]::Create((Join-Path $bd ($lbLong + 'file.bin'))); $fs.SetLength(1MB + $bi * 4096); $fs.Close()
    }
    $lbAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'scan-large-items.ps1'), [ref]$null, [ref]$null)
    $lbSet = @($lbAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and '$moreLine', '$budget' -contains $n.Left.Extent.Text }, $false))
    foreach ($bl in 'zh-TW', 'en') {
        $lbSession = Join-Path $work "lb-session-$bl"
        $lbOut = Run 'scan-large-items.ps1' @('-SessionDir', $lbSession, '-Roots', $lbRoot, '-MinSizeMB', '1', '-ExcludePattern', 'pcc-no-match', '-Lang', $bl)
        $lb = Read-PccJson (Join-Path $lbSession 'large-items.json')
        $lbLines = @($lbOut -split "`r?`n" | Where-Object { $_.Trim() })
        Assert ($lb -and @($lb.largeFiles).Count -eq 40 -and @($lb.rootFolders).Count -eq 40 -and (@($lb.notes) -join ' ') -match 'Data Deduplication') "large-items.json 仍有完整清單，並註明 Data Deduplication 磁碟區的大小會高估（$bl）"
        Assert ($lbOut.Length -le 6000 -and $lbOut -match 'large-items\.json' -and $lbOut -match '(未顯示|not shown)') "長路徑很多時文字輸出不超過 6000 字，並提示其餘的在 JSON（$bl：$($lbOut.Length) 字）"
        # 「未顯示」那一行預留的字數（腳本裡的 5800 − $budget，在該語言下算出來）不能少於實際那一行（行數以五位數計）加換行，
        # 整份輸出才會在 5800 字的預算內
        $lbReserve = & {
            $oldLang = $script:PccLang; $script:PccLang = $bl
            try { foreach ($as in $lbSet) { . ([scriptblock]::Create($as.Extent.Text)) }; 5800 - $budget } finally { $script:PccLang = $oldLang }
        }
        $lbMore = "$(@($lbLines | Where-Object { $_ -match '(未顯示|not shown)' })[0])"; $lbDigits = ([regex]::Match($lbMore, '\d+')).Value.Length
        Assert ($lbMore -and $lbDigits -ge 1 -and $lbReserve -ge ($lbMore.Length + 2 + (5 - $lbDigits)) -and $lbOut.Length -le 5800) "「未顯示」那一行預留 $lbReserve 字，不少於實際的 $($lbMore.Length) 字加換行；整份輸出在 5800 字的預算內（$bl：$($lbOut.Length) 字）"
        $lbFileRows = @($lbLines | Where-Object { $_ -match 'file\.bin' }); $lbDirRows = @($lbLines | Where-Object { $_ -match [regex]::Escape($lbLong) -and $_ -notmatch 'file\.bin' })
        Assert ($lbLines[0] -match '(個檔案|files in)' -and $lbFileRows.Count -ge 3 -and $lbDirRows.Count -ge 3 -and $lbFileRows[0] -match ($lbLong + '40') -and $lbDirRows[0] -match ($lbLong + '40')) "總計在最前面，大型檔案與資料夾兩段都保留最大的幾項（$bl：檔案 $($lbFileRows.Count) 行、資料夾 $($lbDirRows.Count) 行）"
    }

    Write-Host '== scan-system-items（一般權限不會失敗） =='
    $sysSession = Join-Path $work 'sys-session'
    $sysOut = Run 'scan-system-items.ps1' @('-SessionDir', $sysSession, '-SkipComponentStore', '-Lang', 'en')
    $sys = Read-PccJson (Join-Path $sysSession 'system-items.json')
    Assert ($null -ne $sys -and @($sys.items).Count -ge 10) "產生 system-items.json（$(@($sys.items).Count) 項）"
    Assert (@($sys.items | Where-Object Risk -ne 'C').Count -eq 0) '系統層項目全部是 C 類'
    Assert (@($sys.items | Where-Object { -not $_.Method }).Count -eq 0) '每一項都有官方清理方式'
    Assert (@($sys.items | Where-Object { $_.Status -eq 'needs-admin' -and -not $_.AdminSteps }).Count -eq 0) '需要管理員的項目都附操作步驟'
    if (-not (Test-PccIsAdmin)) { Assert (@($sys.needsAdmin) -contains 'winsxs' -and @($sys.needsAdmin) -contains 'shadow-storage') '非管理員時 WinSxS 與還原點標成需要管理員' }
    Assert (@($sys.items | Group-Object Id | Where-Object Count -gt 1).Count -eq 0 -and @($sys.items | Where-Object { $_.Id -like 'pagefile*' -and $_.Id -notmatch '^pagefile-[a-z]$' }).Count -eq 0) '系統層項目 Id 不重複（分頁檔加上磁碟代號）'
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

    Write-Host '== git 專案掃描（只看檔案系統，不執行 git、不讀 .git 內容） =='
    $gRoot = Join-Path $work 'gitroot'; New-Item -ItemType Directory -Path $gRoot | Out-Null
    $gRoot = Get-PccResolved $gRoot
    # 測試專案只用檔案系統建立（不需要 git）
    function New-FakeRepo([string]$Name, [hashtable]$Files = @{ 'README.md' = 'hi' }, [string]$Root = $gRoot) {
        $d = Join-Path $Root $Name
        New-Item -ItemType Directory -Path (Join-Path $d '.git\objects') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $d '.git\HEAD'), "ref: refs/heads/main`n")
        foreach ($k in $Files.Keys) { $f = Join-Path $d $k; New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null; [IO.File]::WriteAllText($f, $Files[$k]) }
        $d
    }
    $outside = Join-Path $work 'git-outside'; New-Item -ItemType Directory -Path $outside | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $outside 'big.bin'), (New-Object byte[] (3MB)))
    # 一般專案；裡面放一個另外建立的 worktree（.git 是檔案，內容指到 UNC，掃描不會讀）
    $gPlain = New-FakeRepo 'plain' -Files @{ 'README.md' = 'hi'; 'src\a.txt' = 'aaaa' }
    $gNestWt = Join-Path $gPlain '.claude\worktrees\wt1'; New-Item -ItemType Directory -Path $gNestWt -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $gNestWt '.git'), "gitdir: \\127.0.0.1\c$\pcc-test-nowhere\.git\worktrees\wt1`n")
    [IO.File]::WriteAllBytes((Join-Path $gNestWt 'wt.bin'), (New-Object byte[] 4096))
    # 產物：node_modules 旁邊有 package.json 才算；沒有標記檔的不算
    $gArt = New-FakeRepo 'artrepo' -Files @{ 'package.json' = '{}' }
    New-Item -ItemType Directory -Path (Join-Path $gArt 'node_modules\left-pad') -Force | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $gArt 'node_modules\left-pad\index.js'), (New-Object byte[] (2MB)))
    $gNoMk = New-FakeRepo 'nomarker'
    New-Item -ItemType Directory -Path (Join-Path $gNoMk 'node_modules') | Out-Null; [IO.File]::WriteAllText((Join-Path $gNoMk 'node_modules\a.js'), 'x')
    # 很久沒改的專案（.git 裡的時間不算）
    $gOld = New-FakeRepo 'oldrepo'
    Get-ChildItem -LiteralPath $gOld -Recurse -File -Force | ForEach-Object { $_.LastWriteTime = [datetime]'2020-01-02' }
    [IO.File]::WriteAllText((Join-Path $gOld '.git\FETCH_HEAD'), 'x')
    # .git 是 junction（指到外面）：標成連結、不跟進
    $gLinkRepo = Join-Path $gRoot 'gitlink'; New-Item -ItemType Directory -Path $gLinkRepo | Out-Null
    [IO.File]::WriteAllText((Join-Path $gLinkRepo 'README.md'), 'hi')
    New-Item -ItemType Junction -Path (Join-Path $gLinkRepo '.git') -Target $outside | Out-Null
    # .git 裡有 junction、工作目錄裡有 junction：都不跟進，大小不含外面的檔案
    $gInLink = New-FakeRepo 'innerlinks'
    New-Item -ItemType Junction -Path (Join-Path $gInLink '.git\objects\pack') -Target $outside | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $gInLink 'data') -Target $outside | Out-Null
    # .git 裡的檔案符號連結（packed-refs、FETCH_HEAD 指到外面）；沒有建立符號連結的權限時略過
    $fileLinkOk = $false
    try {
        New-Item -ItemType SymbolicLink -Path (Join-Path $gInLink '.git\packed-refs') -Target (Join-Path $outside 'big.bin') -ErrorAction Stop | Out-Null
        New-Item -ItemType SymbolicLink -Path (Join-Path $gInLink '.git\FETCH_HEAD') -Target (Join-Path $outside 'big.bin') -ErrorAction Stop | Out-Null
        $fileLinkOk = $true
    } catch { Write-Host "  （略過檔案符號連結：$($_.Exception.Message)）" }
    # repo 設定裡會執行指令的項目：掃描不執行 git，所以不會被觸發
    $gFsm = New-FakeRepo 'fsmon'
    $fsmMark = Join-Path $work 'fsmonitor-ran.txt'
    [IO.File]::WriteAllText((Join-Path $gFsm '.git\config'), "[core]`n`tfsmonitor = `"cmd /c echo ran> $($fsmMark -replace '\\', '/')`"`n[include]`n`tpath = //127.0.0.1/c$/pcc-test-nowhere.cfg`n")
    # PATH 最前面放一個假的 git：被呼叫就寫標記檔
    $fakeGit = Join-Path $work 'fakegit'; New-Item -ItemType Directory -Path $fakeGit | Out-Null
    $gitMark = Join-Path $fakeGit 'called.txt'
    foreach ($ext in 'cmd', 'bat') { [IO.File]::WriteAllText((Join-Path $fakeGit "git.$ext"), "@echo called %*>>`"$gitMark`"`r`n@exit /b 0`r`n") }
    [IO.File]::WriteAllText((Join-Path $fakeGit 'git.ps1'), "Add-Content -LiteralPath '$gitMark' -Value 'called ps1'")
    $oldPath = $env:PATH
    try {
        $env:PATH = "$fakeGit;$env:PATH"
        & cmd.exe /c 'git --version' | Out-Null
        Assert (Test-Path -LiteralPath $gitMark) '對照：假的 git 在 PATH 最前面，被呼叫會留下標記檔'
        Remove-Item -LiteralPath $gitMark -Force
        $gpSession = Join-Path $work 'gp-session'
        $gpOut = Run 'scan-git-projects.ps1' @('-SessionDir', $gpSession, '-Roots', $gRoot, '-RecentDays', '30', '-MinArtifactMB', '0')
    } finally { $env:PATH = $oldPath }
    Assert (-not (Test-Path -LiteralPath $gitMark)) '掃描期間完全沒有呼叫 git（假 git 的標記檔不存在）'
    Assert (-not (Test-Path -LiteralPath $fsmMark)) 'repo 設定的 core.fsmonitor 沒有被執行'
    $gp = Read-PccJson (Join-Path $gpSession 'git-projects.json')
    $pBy = @{}; foreach ($x in @($gp.projects)) { $pBy[(Split-Path $x.Path -Leaf)] = $x }
    Assert ($null -ne $gp -and $gp.gitRun -eq $false -and $gp.note -match '不對 repo 執行 git' -and $gpOut -match '不對 repo 執行 git') "結果與文字輸出都註明不執行 git、請自行確認（輸出：$(($gpOut -split "`n" | Select-Object -Last 2) -join ' ')）"
    Assert ((@($pBy.Keys | Sort-Object) -join ',') -eq 'artrepo,fsmon,gitlink,innerlinks,nomarker,oldrepo,plain,wt1') "找到 8 個專案（$(@($pBy.Keys | Sort-Object) -join ',')）"
    Assert (-not ($gp.projects | Where-Object { $_.PSObject.Properties['Verdict'] -or $_.PSObject.Properties['Remotes'] -or $_.PSObject.Properties['Branches'] })) '沒有保留／可移除的判斷，也沒有遠端、分支資訊'
    Assert ($pBy['plain'].GitKind -eq 'dir' -and $pBy['wt1'].GitKind -eq 'file' -and $pBy['gitlink'].GitKind -eq 'link' -and $pBy['gitlink'].GitKindText -match '連結，未展開') ".git 是資料夾、檔案、連結分別標出（$($pBy['plain'].GitKind)、$($pBy['wt1'].GitKind)、$($pBy['gitlink'].GitKind)）"
    Assert (@($pBy['plain'].Nested) -contains $gNestWt -and $pBy['plain'].WorkBytes -lt 4096 -and $pBy['wt1'].WorkBytes -ge 4096) "放在專案裡的 worktree 另外列出，不重複計算（$($pBy['plain'].WorkBytes)、$($pBy['wt1'].WorkBytes)）"
    $artA = @($pBy['artrepo'].Artifacts)
    Assert ($artA.Count -eq 1 -and $artA[0].Kind -eq 'Node.js' -and $artA[0].Bytes -ge 2MB -and $artA[0].Rebuild -match 'npm install' -and $pBy['artrepo'].ArtifactBytes -ge 2MB -and $pBy['artrepo'].Bytes -ge 2MB) "列出可重建的產物與重建方式（$(@($artA | ForEach-Object { "$($_.Kind) $($_.Bytes)" }) -join ', ')）"
    Assert (@($pBy['nomarker'].Artifacts).Count -eq 0 -and $pBy['nomarker'].ArtifactBytes -eq 0) '旁邊沒有專案檔的 node_modules 不算產物'
    $oldLw = "$($pBy['oldrepo'].LastWrite)"; if ($pBy['oldrepo'].LastWrite -is [datetime]) { $oldLw = $pBy['oldrepo'].LastWrite.ToString('yyyy-MM-dd') }
    Assert ($oldLw -match '^2020-01-02' -and -not $pBy['oldrepo'].Recent -and $pBy['plain'].Recent) "最後修改時間依檔案系統（不看 .git 裡的檔案）（$oldLw）"
    Assert ($pBy['gitlink'].Bytes -lt 1MB -and $pBy['gitlink'].GitBytes -eq 0) ".git 是 junction 時不跟進，不計入外面的檔案（$($pBy['gitlink'].Bytes)）"
    Assert ($pBy['innerlinks'].Bytes -lt 1MB -and $pBy['innerlinks'].Links -ge 1 -and $gpOut -match '個連結，未展開') ".git 裡與工作目錄裡的 junction 不跟進（$($pBy['innerlinks'].Bytes)、連結 $($pBy['innerlinks'].Links)）"
    if ($fileLinkOk) { Assert ($pBy['innerlinks'].GitBytes -lt 1MB) ".git 裡的檔案符號連結（packed-refs、FETCH_HEAD）不跟進（$($pBy['innerlinks'].GitBytes)）" }
    # 靜態檢查：掃描腳本沒有執行 git、也沒有讀檔內容的指令
    $gsCode = @(Get-Content -LiteralPath (Join-Path $scripts 'scan-git-projects.ps1') -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*#' } | ForEach-Object { $_ -replace "'[^']*'", "''" -replace '"[^"]*"', '""' })
    $gsBad = @($gsCode | Where-Object { $_ -match '(?i)\bgit(\.exe)?\b\s*(@|-C|rev-parse|status|log|config|worktree)|Invoke-PccGit|Get-Command\s+git|Start-Process|Get-Content|ReadAll|OpenRead|OpenText|StreamReader|Import-Csv|ConvertFrom-Json|Select-String' })
    Assert ($gsBad.Count -eq 0) "scan-git-projects.ps1 沒有執行 git 或讀檔內容的指令（$($gsBad -join ' | ')）"
    Assert (-not (Get-Command Invoke-PccGit -ErrorAction SilentlyContinue) -and -not (Get-Command Get-PccGitNetworkRisk -ErrorAction SilentlyContinue) -and -not (Test-Path (Join-Path $scripts 'remove-worktree.ps1')) -and -not (Test-Path (Join-Path $scripts 'clean-project-artifacts.ps1'))) '執行 git 的函式與需要 git 判斷的刪除腳本都已移除'

    Assert ($gp.note -match 'core\.fsmonitor' -and $gpOut -match 'core\.fsmonitor') '建議使用者自己執行 git 時，提醒來路不明的專案可能藉設定執行程式（core.fsmonitor）'
    # 名稱像產物、但旁邊沒有對應專案檔的資料夾是一般資料夾：裡面的產物要找得到（build\node_modules、build\bin\tool\target）；
    # node_modules、venv 這類套件資料夾例外，旁邊沒有專案檔時不往裡面找
    $gRoot2 = Join-Path $work 'gitroot2'; New-Item -ItemType Directory -Path $gRoot2 | Out-Null; $gRoot2 = Get-PccResolved $gRoot2
    $gNested = New-FakeRepo 'nestedart' -Root $gRoot2 -Files @{ 'README.md' = 'hi'; 'build\package.json' = '{}'; 'build\node_modules\dep\index.js' = 'xxxx'
        'build\bin\tool\Cargo.toml' = '[package]'; 'build\bin\tool\target\debug\t.bin' = 'yyyy'
        'node_modules\pkg\package.json' = '{}'; 'node_modules\pkg\node_modules\inner\i.js' = 'zz'
        'venv\Lib\site-packages\mod\a.py' = 'x'; 'venv\Lib\site-packages\mod\__pycache__\a.pyc' = 'x' }
    $gp2Session = Join-Path $work 'gp2-session'
    $gp2Out = Run 'scan-git-projects.ps1' @('-SessionDir', $gp2Session, '-Roots', $gRoot2, '-MinArtifactMB', '0')
    $np = @((Read-PccJson (Join-Path $gp2Session 'git-projects.json')).projects | Where-Object { (Split-Path $_.Path -Leaf) -eq 'nestedart' })[0]
    $npArts = @($np.Artifacts | Where-Object { $_ } | ForEach-Object { $_.Path.Substring($gNested.Length + 1) + '=' + $_.Kind } | Sort-Object)
    Assert (($npArts -join ',') -eq 'build\bin\tool\target=Rust,build\node_modules=Node.js') "名稱相符但不是產物的資料夾（build、bin）裡面的產物有列出；沒有專案檔的 node_modules、venv 不往裡面找（$($npArts -join ', ')）"
    Assert ($np -and $np.ArtifactsTruncated -eq $false -and $gp2Out -notmatch '產物只找了一部分') '產物找完時 ArtifactsTruncated 是 false，輸出沒有提示'
    # 資料夾太多、產物沒有找完時要提示（用很小的上限模擬）；專案大小不受影響
    $gp3Session = Join-Path $work 'gp3-session'
    $gp3Out = Run 'scan-git-projects.ps1' @('-SessionDir', $gp3Session, '-Roots', $gRoot2, '-MinArtifactMB', '0', '-MaxDirsPerProject', '1')
    $np3 = @((Read-PccJson (Join-Path $gp3Session 'git-projects.json')).projects | Where-Object { (Split-Path $_.Path -Leaf) -eq 'nestedart' })[0]
    Assert ($np3 -and $np3.ArtifactsTruncated -eq $true -and $gp3Out -match '產物只找了一部分' -and [int64]$np3.Bytes -eq [int64]$np.Bytes -and @($np3.Artifacts).Count -lt 2) "產物搜尋超過上限時標 ArtifactsTruncated 並在輸出提示，專案大小照算（$($np3.Bytes) / $($np.Bytes)）"
    Assert ($gp3Out -match '-MaxDirsPerProject') '產物沒找完的提示說明可以用 -MaxDirsPerProject 調高上限'
    # -MaxDirsPerProject 至少要 1：0 或負數會讓每個專案一項產物都找不到，直接拒絕，不產生結果檔
    $gp4Session = Join-Path $work 'gp4-session'
    # 5.1 依主控台寬度把錯誤訊息切行（切在哪裡依腳本路徑長度而定，可能切在參數名稱中間），所以逐行取文字、去掉換行與空白後再比對
    $gp4Out = (& { $ErrorActionPreference = 'Continue'; & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scripts 'scan-git-projects.ps1') -SessionDir $gp4Session -Roots $gRoot2 -MaxDirsPerProject 0 2>&1 | ForEach-Object { "$_" } }) -join '' -replace '\s'
    $gp4Exit = $LASTEXITCODE
    Assert ($gp4Exit -ne 0 -and $gp4Out -match 'MaxDirsPerProject' -and -not (Test-Path -LiteralPath (Join-Path $gp4Session 'git-projects.json'))) "-MaxDirsPerProject 0 被拒絕，不產生結果檔（結束代碼 $gp4Exit）"
    # 巢狀專案的資料夾名稱剛好是產物名稱（build、vendor、deps）：它另外列成一個專案，裡面的產物只算在它自己，
    # 外層專案不重複計算，也不把整個巢狀專案當成產物。外層自己的產物（lib\bin\tool\target，要進名稱相符的 bin 才找得到）仍要列出
    $gRoot3 = Join-Path $work 'gitroot3'; New-Item -ItemType Directory -Path $gRoot3 | Out-Null; $gRoot3 = Get-PccResolved $gRoot3
    $gDup = New-FakeRepo 'dupouter' -Root $gRoot3 -Files @{ 'README.md' = 'hi'; 'mix.exs' = 'x'; 'lib\bin\tool\Cargo.toml' = '[package]'; 'lib\bin\tool\target\debug\t.bin' = 'x' }
    [void](New-FakeRepo 'dupouter\build' -Root $gRoot3 -Files @{ 'package.json' = '{}'; 'node_modules\dep\index.js' = 'x' })
    [void](New-FakeRepo 'dupouter\vendor' -Root $gRoot3 -Files @{ 'Cargo.toml' = '[package]'; 'target\debug\v.bin' = 'x' })
    # deps 旁邊有 mix.exs，依規則是外層專案的 Elixir 產物；但它自己是一個專案，不能整個算成外層的產物
    [void](New-FakeRepo 'dupouter\deps' -Root $gRoot3 -Files @{ 'package.json' = '{}'; 'node_modules\d2\i.js' = 'x' })
    # 四項產物的大小都不同，重複計算時總和一定對不上
    $dupArtDirs = @('lib\bin\tool\target', 'build\node_modules', 'vendor\target', 'deps\node_modules' | ForEach-Object { Join-Path $gDup $_ })
    $dupKb = 200; foreach ($d in $dupArtDirs) { [IO.File]::WriteAllBytes((Join-Path $d 'pad.bin'), (New-Object byte[] ($dupKb * 1KB))); $dupKb += 150 }
    $dupDisk = [int64]0; foreach ($d in $dupArtDirs) { $dupDisk += [int64](Invoke-PccWalk -Root $d).Bytes }
    $gp5Session = Join-Path $work 'gp5-session'
    Run 'scan-git-projects.ps1' @('-SessionDir', $gp5Session, '-Roots', $gRoot3, '-MinArtifactMB', '0') | Out-Null
    $gp5 = Read-PccJson (Join-Path $gp5Session 'git-projects.json')
    $dBy = @{}; foreach ($x in @($gp5.projects)) { $dBy[$x.Path.Substring($gRoot3.Length + 1)] = $x }
    $dArts = { param($k) @(@($dBy[$k].Artifacts) | Where-Object { $_ } | ForEach-Object { $_.Path.Substring($gDup.Length + 1) + '=' + $_.Kind } | Sort-Object) -join ',' }
    Assert ((@($dBy.Keys | Sort-Object) -join ',') -eq 'dupouter,dupouter\build,dupouter\deps,dupouter\vendor') "外層專案與三個巢狀專案各列成一個專案（$(@($dBy.Keys | Sort-Object) -join ',')）"
    Assert ((& $dArts 'dupouter') -eq 'lib\bin\tool\target=Rust' -and [int64]$dBy['dupouter'].ArtifactBytes -eq [int64](Invoke-PccWalk -Root $dupArtDirs[0]).Bytes) "外層專案只列它自己的產物：名稱是產物名稱的巢狀專案不當成產物，裡面的產物也不算進外層（$(& $dArts 'dupouter')；$($dBy['dupouter'].ArtifactBytes)）"
    Assert ((& $dArts 'dupouter\build') -eq 'build\node_modules=Node.js' -and (& $dArts 'dupouter\vendor') -eq 'vendor\target=Rust' -and (& $dArts 'dupouter\deps') -eq 'deps\node_modules=Node.js') "巢狀專案裡的產物列在巢狀專案自己底下（$(& $dArts 'dupouter\build')；$(& $dArts 'dupouter\vendor')；$(& $dArts 'dupouter\deps')）"
    $dAll = @($gp5.projects | ForEach-Object { @($_.Artifacts) } | Where-Object { $_ } | ForEach-Object { $_.Path.ToLowerInvariant() })
    Assert ($dAll.Count -eq 4 -and @($dAll | Select-Object -Unique).Count -eq 4 -and $dupDisk -gt 0 -and [int64]$gp5.summary.artifactBytes -eq $dupDisk) "沒有產物同時出現在兩個專案，summary.artifactBytes 等於磁碟上實際產物的總和（$($gp5.summary.artifactBytes) / $dupDisk；$($dAll.Count) 項）"

    # 掃描範圍：預設只找開發資料夾，下載、OneDrive 等排除
    $fpr = Join-Path $work 'fake-profile'
    foreach ($d in 'source', 'Code\inner', 'Downloads\GitHub', 'OneDrive\Documents\GitHub', 'Desktop', 'Videos') { New-Item -ItemType Directory -Path (Join-Path $fpr $d) -Force | Out-Null }
    $fdr = Join-Path $work 'fake-drive'; foreach ($d in 'src', 'Downloads', 'Users') { New-Item -ItemType Directory -Path (Join-Path $fdr $d) -Force | Out-Null }
    $dfr = Get-PccGitDefaultRoots -UserProfile $fpr -Documents (Join-Path $fpr 'OneDrive\Documents') -DriveRoots @($fdr) -Excluded @((Join-Path $fpr 'Downloads'), (Join-Path $fpr 'OneDrive'))
    $workR = Get-PccResolved $work
    $dfRoots = @($dfr.Roots | ForEach-Object { $_.Substring($workR.Length).TrimStart('\') })
    Assert (($dfRoots -join '|') -eq 'fake-profile\source|fake-profile\Code|fake-drive\src' -and @($dfr.Skipped | Where-Object Reason -eq 'excluded').Count -eq 1) "預設範圍只含開發資料夾，下載與 OneDrive 裡的不掃（$($dfRoots -join ', ')；略過 $(@($dfr.Skipped).Count)）"
    $scR = Join-Path $work 'scope-root'
    foreach ($n in 'Downloads\dlrepo', 'Desktop\dkrepo', 'OneDrive\odrepo', 'OneDrive - Contoso\odcrepo') { New-FakeRepo (Split-Path $n -Leaf) -Root (Join-Path $scR (Split-Path $n -Parent)) | Out-Null }
    New-FakeRepo 'okrepo' -Root (Join-Path $scR 'ok') | Out-Null
    $scS = Join-Path $work 'gp-session-scope'
    $scOut = Run 'scan-git-projects.ps1' @('-SessionDir', $scS, '-Roots', $scR)
    $scS2 = Join-Path $work 'gp-session-unc'; Run 'scan-git-projects.ps1' @('-SessionDir', $scS2, '-Roots', '\\127.0.0.1\c$\pcc-test-nowhere') | Out-Null
    $scS3 = Join-Path $work 'gp-session-missing'; Run 'scan-git-projects.ps1' @('-SessionDir', $scS3, '-Roots', (Join-Path $work 'no-such-root')) | Out-Null
    $scJ = Read-PccJson (Join-Path $scS 'git-projects.json')
    Assert ((@($scJ.projects | ForEach-Object Name) -join ',') -eq 'okrepo' -and @($scJ.scope.excludedNames) -contains 'Downloads') "-Roots 底下的 Downloads、Desktop、OneDrive、OneDrive - 公司名 也不進入（$(@($scJ.projects | ForEach-Object Path) -join ', ')）"
    $skU = @((Read-PccJson (Join-Path $scS2 'git-projects.json')).scope.skippedRoots); $skM = @((Read-PccJson (Join-Path $scS3 'git-projects.json')).scope.skippedRoots)
    Assert ($skU.Count -eq 1 -and $skU[0].Reason -eq 'not-local' -and $skM.Count -eq 1 -and $skM[0].Reason -eq 'missing' -and $scOut -match '掃描範圍') "-Roots 是 UNC 或不存在時略過並列出（$(@($skU + $skM | ForEach-Object { "$($_.Path)=$($_.Reason)" }) -join '; ')）"

    # 掃描起點的本機路徑檢查
    foreach ($v in @('\\127.0.0.1\c$\x', '//localhost/c$/x', '\??\UNC\127.0.0.1\c$\x', 'Z:x', 'C:\x::$DATA')) { Assert ([bool](Get-PccUnsafePathReason $v)) "掃描起點不接受 [$v]（$(Get-PccUnsafePathReason $v)）" }
    Assert ($null -eq (Get-PccUnsafePathReason $gRoot)) '本機固定磁碟上的資料夾可以當掃描起點'
    # 含 ~ 的 UNC：GetFullPath 會把 ~ 當成短檔名、經 SMB 到該主機查長檔名，所以必須在任何檔案系統呼叫之前就拒絕（不存在的分享要等 2 秒以上）
    foreach ($v in @('\\127.0.0.1\nosuchshare\ABCDEF~1', '//127.0.0.1/nosuchshare/ABCDEF~1', '\\?\C:\ABCDEF~1', '\\?\UNC\127.0.0.1\nosuchshare\ABCDEF~1', '\\.\C:\ABCDEF~1', 'C:ABCDEF~1')) {
        $sw = [Diagnostics.Stopwatch]::StartNew(); $why = Get-PccUnsafePathReason (ConvertTo-PccArgPath $v); $sw.Stop()
        Assert ($why -and $sw.ElapsedMilliseconds -lt 1000) "惡意掃描起點 [$v] 在開啟前就被拒絕（$why；$($sw.ElapsedMilliseconds) ms）"
    }
    Assert ((ConvertTo-PccLexicalFullPath 'C:\PROGRA~1\a\..\b') -eq 'C:\PROGRA~1\b') '路徑正規化只處理字串，不展開短檔名（不查檔案系統）'
    Assert ((ConvertTo-PccArgPath 'rel\x') -eq (Join-Path (Get-Location).ProviderPath 'rel\x') -and (ConvertTo-PccArgPath '\\h\s\x') -eq '\\h\s\x') '相對路徑用目前資料夾補齊；UNC 原樣交給檢查拒絕'
    # 檢查順序：磁碟代號不是本機固定磁碟（例如網路磁碟機 Z:）時，不能進入路徑正規化或讀取屬性（用替身函式記錄呼叫順序）
    $realDrive = ${function:Get-PccDriveProblem}; $realLex = ${function:ConvertTo-PccLexicalFullPath}
    $script:pccOrder = @()
    try {
        ${function:Get-PccDriveProblem} = { param($Letter, $Depth) $script:pccOrder += "drive:$Letter"; "drive ${Letter}: is Network, not a fixed local drive" }
        ${function:ConvertTo-PccLexicalFullPath} = { param($Path) $script:pccOrder += 'lexical'; $Path }
        $why = Get-PccUnsafePathReason 'Z:\ABCDEF~1\x'
    } finally { ${function:Get-PccDriveProblem} = $realDrive; ${function:ConvertTo-PccLexicalFullPath} = $realLex }
    Assert ($why -match 'Network' -and ($script:pccOrder -join ',') -eq 'drive:Z') "網路磁碟機上的路徑只檢查磁碟代號就拒絕，不會先正規化路徑（呼叫順序：$($script:pccOrder -join ', ')）"
    $scS4 = Join-Path $work 'gp-session-unc-short'
    $sw = [Diagnostics.Stopwatch]::StartNew(); $scOut4 = Run 'scan-git-projects.ps1' @('-SessionDir', $scS4, '-Roots', '\\127.0.0.1\nosuchshare\ABCDEF~1'); $sw.Stop()
    $skS = @((Read-PccJson (Join-Path $scS4 'git-projects.json')).scope.skippedRoots)
    Assert ($skS.Count -eq 1 -and $skS[0].Reason -eq 'not-local' -and $scOut4 -match '指定的位置都沒有掃描' -and $scOut4 -notmatch '預設的開發資料夾）') "scan-git-projects 的 -Roots 是含 ~ 的 UNC 時直接略過，並說明指定的位置都沒有掃描（$([int]$sw.Elapsed.TotalSeconds) 秒）"
    # scan-large-items、organize-plan：先用字串與磁碟代號檢查，通過後才解析路徑（不存在的磁碟代號代表「不是本機固定磁碟」，不會碰到網路）
    $noDrive = @([char[]]([int][char]'P'..[int][char]'Y') | Where-Object { -not (Test-Path "$($_):\") -and -not ([System.IO.DriveInfo]::GetDrives() | Where-Object Name -eq "$($_):\") })[0]
    $liRoot = Join-Path $work 'li-root'; New-Item -ItemType Directory -Path $liRoot -Force | Out-Null
    # powershell -File 不能傳陣列，所以每種 -Roots 各跑一次
    $liRun = { param($tag, $root) $d = Join-Path $work "li-session-$tag"; Run 'scan-large-items.ps1' @('-SessionDir', $d, '-Roots', $root, '-MinSizeMB', '1') | Out-Null; Read-PccJson (Join-Path $d 'large-items.json') }
    $liJ = & $liRun 'unc' '\\127.0.0.1\nosuchshare\ABCDEF~1'
    Assert ($liJ -and @($liJ.roots).Count -eq 0 -and @($liJ.skippedRoots).Count -eq 1) "scan-large-items 的 -Roots 是含 ~ 的 UNC 時略過並記在 skippedRoots，不會改掃所有磁碟（$(@($liJ.skippedRoots | ForEach-Object Reason) -join '; ')）"
    if ($noDrive) {
        $liJ2 = & $liRun 'nodrive' "$($noDrive):\ABCDEF~1"
        Assert ($liJ2 -and @($liJ2.roots).Count -eq 0 -and "$(@($liJ2.skippedRoots)[0].Reason)" -match "drive $($noDrive):") "scan-large-items 的 -Roots 不在本機固定磁碟上時，只看磁碟代號就略過（$(@($liJ2.skippedRoots)[0].Reason)）"
    }
    $liJ3 = & $liRun 'ok' $liRoot
    Assert ($liJ3 -and @($liJ3.roots).Count -eq 1 -and @($liJ3.skippedRoots).Count -eq 0) 'scan-large-items 的本機 -Roots 照常掃描'
    $opOut = Run 'organize-plan.ps1' @('-SessionDir', (Join-Path $work 'op-session-unc'), '-Root', '\\127.0.0.1\nosuchshare\ABCDEF~1', '-AllowUnsafeRoot')
    Assert ($opOut -match '只能整理本機固定磁碟上的資料夾') "organize-plan 的 -Root 是 UNC 時拒絕，-AllowUnsafeRoot 也不放寬"
    if ($noDrive) {
        $opOut2 = Run 'organize-plan.ps1' @('-SessionDir', (Join-Path $work 'op-session-nodrive'), '-Root', "$($noDrive):\ABCDEF~1")
        Assert ($opOut2 -match '只能整理本機固定磁碟上的資料夾' -and $opOut2 -match "drive $($noDrive):") "organize-plan 的 -Root 不在本機固定磁碟上時，只看磁碟代號就拒絕（$noDrive`:）"
    }
    foreach ($pair in @(@('scan-large-items.ps1', 'Resolve-PccRealPath $r'), @('organize-plan.ps1', 'Resolve-Path -LiteralPath $Root'))) {
        $src = [IO.File]::ReadAllText((Join-Path $scripts $pair[0]))
        $iCheck = $src.IndexOf('Get-PccUnsafePathReason'); $iResolve = $src.IndexOf($pair[1])
        Assert ($iCheck -ge 0 -and $iResolve -gt $iCheck) "$($pair[0]) 先檢查路徑，才解析路徑"
    }
    # 路徑上的連結指到網路位置、磁碟代號對應到網路位置時都要拒絕。這一段只做字串檢查：連結只指向測試資料夾裡自己建立的資料夾，
    # 連結記錄的目標與磁碟代號的對應都用假的字串代入；不建立指向網路位置的連結、不建立虛擬磁碟、不連網路
    $lnkReal = Join-Path $work 'link-real'; $lnkJ = Join-Path $work 'link-j'
    New-Item -ItemType Directory -Path $lnkReal | Out-Null; New-Item -ItemType Junction -Path $lnkJ -Target $lnkReal | Out-Null
    Assert ($null -eq (Get-PccUnsafePathReason (Join-Path $lnkJ 'x'))) '路徑上的 junction 指到本機資料夾時可以接受'
    $origLinkTarget = ${function:Get-PccLinkTarget}
    try {
        foreach ($fakeTarget in '\\127.0.0.1\c$\pcc-test-nowhere', '\\localhost\share\x', '//127.0.0.1/c$/x', '\Device\Mup\127.0.0.1\c$') {
            $script:PccFakeLinkTarget = $fakeTarget
            ${function:Get-PccLinkTarget} = { param([string]$Path) $script:PccFakeLinkTarget }
            $why = "$(Get-PccUnsafePathReason (Join-Path $lnkJ 'x'))"
            Assert ($why -match 'not an absolute path on a drive letter' -and $why.Contains($fakeTarget)) "路徑上的連結記錄的目標是 $fakeTarget 時不接受，只看字串就拒絕（$why）"
        }
        ${function:Get-PccLinkTarget} = { param([string]$Path) $null }
        Assert ("$(Get-PccUnsafePathReason (Join-Path $lnkJ 'x'))" -match 'link target could not be read') '讀不到連結記錄的目標時不接受'
    } finally { ${function:Get-PccLinkTarget} = $origLinkTarget }
    # 連結本身記錄的目標（\??\UNC\…、\\?\UNC\…）會轉成 \\主機\…，再被上面的檢查拒絕（用同名函式模擬 Get-Item 的回傳，不碰檔案系統）
    $fakeLink = { param($raw) function Get-Item { [pscustomobject]@{ LinkTarget = $raw } }; Get-PccLinkTarget 'C:\pcc-test-fake-link' }
    foreach ($pair in @(@('\??\UNC\127.0.0.1\c$\x', '\\127.0.0.1\c$\x'), @('\\?\UNC\localhost\share\y', '\\localhost\share\y'), @('\\127.0.0.1\c$\w', '\\127.0.0.1\c$\w'))) {
        $got = & $fakeLink $pair[0]
        Assert ($got -eq $pair[1] -and [bool](Get-PccUnsafePathReason $got)) "連結記錄的目標 $($pair[0]) 轉成 $($pair[1]) 並被拒絕（實際：$got）"
    }
    $gotLocal = & $fakeLink "\??\$lnkReal"
    Assert ($gotLocal -eq $lnkReal -and $null -eq (Get-PccUnsafePathReason $gotLocal)) "連結記錄的目標是 \??\ 加本機路徑時去掉前綴並接受（實際：$gotLocal）"
    # Windows PowerShell 5.1 的 Target 可能是去掉前綴、只剩「UNC\主機\分享\…」的形式：一樣是網路位置，要轉成 \\主機\… 再被拒絕，
    # 不能當成相對路徑接到連結所在的資料夾後面（只用帶 Target 屬性的替身物件做字串檢查，不建立連結、不存取網路）
    $fakeLink51 = { param($raw) function Get-Item { [pscustomobject]@{ Target = @($raw) } }; Get-PccLinkTarget 'C:\pcc-test-fake-link\j' }
    foreach ($pair in @(@('UNC\127.0.0.1\c$\x', '\\127.0.0.1\c$\x'), @('unc\localhost\share\y', '\\localhost\share\y'))) {
        $got = & $fakeLink51 $pair[0]
        Assert ($got -eq $pair[1] -and [bool](Get-PccUnsafePathReason $got)) "連結的 Target 是 $($pair[0]) 時轉成 $($pair[1]) 並被拒絕，不會接成本機路徑（實際：$got）"
    }
    Assert ((& $fakeLink51 'sub\dir') -eq 'C:\pcc-test-fake-link\sub\dir' -and (& $fakeLink51 'UNCLE\dir') -eq 'C:\pcc-test-fake-link\UNCLE\dir') '相對的 Target（包含名稱只是以 UNC 開頭的資料夾）仍然接在連結所在的資料夾後面'
    # 磁碟代號對應的裝置（QueryDosDevice 回傳的字串）：只接受本機磁碟區，或對應到另一個通過檢查的本機路徑
    Assert ($null -eq (Get-PccDeviceTargetProblem 'Q' @('\Device\HarddiskVolume3'))) '磁碟代號對應到本機磁碟區時可以接受'
    Assert ($null -eq (Get-PccDeviceTargetProblem 'Q' @("\??\$lnkReal"))) '磁碟代號對應到本機資料夾時可以接受'
    foreach ($devTarget in '\??\UNC\127.0.0.1\c$', '\Device\LanmanRedirector\;Q:0000000000012345\127.0.0.1\c$', '\Device\Mup\127.0.0.1\c$', '\Device\CdRom0', '\Device\HarddiskVolume3\x', '\??\Volume{00000000-0000-0000-0000-000000000000}') {
        $why = "$(Get-PccDeviceTargetProblem 'Q' @($devTarget))"
        Assert ($why -eq "drive Q: maps to $devTarget") "磁碟代號對應到 $devTarget 時不接受（$why）"
    }
    Assert ("$(Get-PccDeviceTargetProblem 'Q' @('\Device\HarddiskVolume3', '\Device\Mup\127.0.0.1\c$'))" -match 'maps to \\Device\\Mup') '磁碟代號有多個對應時，其中一個不是本機磁碟區就不接受'
    Assert ("$(Get-PccDeviceTargetProblem 'Q' @("\??\$lnkReal") 4)" -match 'maps to') '磁碟代號一層層對應太多次時不接受'
    if ($noDrive) { Assert ("$(Get-PccDeviceTargetProblem 'Q' @("\??\$($noDrive):\x"))" -match "is substituted for .*drive $($noDrive):") "磁碟代號對應到不是本機固定磁碟的磁碟代號時不接受（$noDrive`:）" }
    try {
        $script:PccFakeLinkTarget = '\\127.0.0.1\c$\pcc-test-nowhere'
        ${function:Get-PccLinkTarget} = { param([string]$Path) $script:PccFakeLinkTarget }
        Assert ("$(Get-PccDeviceTargetProblem 'Q' @("\??\$lnkJ\x"))" -match 'is substituted for') '磁碟代號對應的路徑上有連結指到網路位置時不接受'
    } finally { ${function:Get-PccLinkTarget} = $origLinkTarget }
    Assert ("${function:Get-PccDriveProblem}" -match 'Get-PccDeviceTargetProblem \$L \$targets \$Depth' -and $null -eq (Get-PccDriveProblem $work.Substring(0, 1))) 'Get-PccDriveProblem 用同一個函式判斷實際查到的對應；測試資料夾所在的磁碟通過檢查'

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
    # Service Worker 的 CacheStorage：一般資料夾會列出；本身是 junction（指到測試資料夾裡另一個位置）時略過，不量連結指向的內容
    New-FakeFile (Join-Path $fL 'FakeChat\Service Worker\CacheStorage\c1\data.bin') 4096
    $csOutside = Join-Path $work 'cs-outside'; New-FakeFile (Join-Path $csOutside 'big.bin') (3MB)
    New-Item -ItemType Directory -Path (Join-Path $fL 'LinkedApp\Service Worker') -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $fL 'LinkedApp\Service Worker\CacheStorage') -Target $csOutside | Out-Null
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
    Assert (@($ad.caches | Where-Object { $_.Display -like '*FakeChat\Service Worker\CacheStorage' }).Count -eq 1 -and @($ad.caches | Where-Object { $_.Display -like '*LinkedApp*' -or [int64]$_.Bytes -ge 3MB }).Count -eq 0) 'Service Worker 的 CacheStorage 本身是 junction 時略過，不量連結指向的內容；一般的 CacheStorage 照常列出'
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
    # 只取出腳本裡的查詢函式來測，不執行整支腳本
    $ctAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'scan-cleanup-targets.ps1'), [ref]$null, [ref]$null)
    foreach ($fn in $ctAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -like '*-PccToolQuery*' }, $false)) { . ([scriptblock]::Create($fn.Extent.Text)) }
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
    # PATH 中有相對路徑時，Get-Command 可能回傳相對位置；這種結果不能執行（用同名函式模擬 Get-Command 的回傳）
    $relQuery = & {
        function Get-Command { [pscustomobject]@{ Source = 'relbin\pcc-rel-tool.cmd' } }
        Start-PccToolQuery 'pcc-rel-tool' @()
    }
    Assert ($null -eq $relQuery) 'Get-Command 回傳相對路徑時不執行查詢指令'
    # 只執行「從 PATH 裡的完整路徑項目找到」的程式。PATH 含「.」、相對或不完整的項目時，同名的程式會從目前資料夾解析出來：
    # 不執行，並記下來（輸出會註明）。假程式只寫一個標記檔、印一行路徑；這裡只改這個測試行程自己的 PATH
    $toolMark = Join-Path $work 'tool-ran.txt'
    $tqX = Join-Path $work 'tq-x'; $tqRel = Join-Path $tqX 'relbin'; $tqTools = Join-Path $tqX 'tools'
    New-Item -ItemType Directory -Path $tqRel, $tqTools | Out-Null
    $fakeTool = "@echo ran>>`"$toolMark`"`r`n@echo %CD%`r`n"
    foreach ($d in $tqX, $tqRel) { [IO.File]::WriteAllText((Join-Path $d 'pcc-cwd-tool.cmd'), $fakeTool) }
    [IO.File]::WriteAllText((Join-Path $tqTools 'pcc-sub-tool.cmd'), $fakeTool)
    $sysPath = "$env:SystemRoot\System32;$env:SystemRoot"
    $oldPath = $env:Path; $oldCwd = [Environment]::CurrentDirectory; $oldLocal = $env:LOCALAPPDATA; $oldTemp = $env:TEMP; $oldTmp = $env:TMP
    # 子程序繼承程序的工作目錄；兩個都切到 X，模擬在 X 裡執行掃描
    Push-Location $tqX; [Environment]::CurrentDirectory = $tqX
    try {
        $tqCases = @(
            @{ Entry = '.'; Must = $true; Text = 'PATH 含「.」' }
            @{ Entry = 'relbin'; Must = $true; Text = 'PATH 含相對路徑' }
            @{ Entry = ($tqX.Substring(0, 2) + 'relbin'); Must = $false; Text = 'PATH 含只有磁碟代號的相對路徑（C:foo）' }
            @{ Entry = ($tqX.Substring(2) + '\relbin'); Must = $false; Text = 'PATH 含沒有磁碟代號的路徑（\foo）' }
            @{ Entry = ($tqX.Substring(2).Replace('\', '/') + '/relbin'); Must = $false; Text = 'PATH 含沒有磁碟代號的正斜線路徑（/foo）' }
        )
        foreach ($c in $tqCases) {
            $env:Path = "$($c.Entry);$sysPath"
            $script:PccToolQuerySkipped = New-Object System.Collections.Generic.List[object]
            $found = [bool](Get-Command 'pcc-cwd-tool' -CommandType Application -ErrorAction SilentlyContinue)
            $tq = Start-PccToolQuery 'pcc-cwd-tool' @()
            $tqSk = $script:PccToolQuerySkipped.ToArray()
            $recorded = $tqSk.Count -eq 1 -and $tqSk[0].Name -eq 'pcc-cwd-tool' -and $tqSk[0].Reason -eq 'relative-path'
            # 這個版本的 PowerShell 沒有經由該項目找到程式時（只有後兩種形式可能如此），沒有東西可記
            $okRec = if ($found) { $recorded } else { -not $c.Must -and $tqSk.Count -eq 0 }
            Assert ($null -eq $tq -and $okRec -and -not (Test-Path -LiteralPath $toolMark)) "$($c.Text)、目前資料夾有同名程式時不執行，並記下來（Get-Command 找到：$found；記錄：$(@($tqSk | ForEach-Object Reason) -join ', ')）"
        }
        # 回歸：目前資料夾是 X，工具在 X 底下的子資料夾、而且該子資料夾以完整路徑列在 PATH → 照常執行
        $tqForms = @(
            @{ Entry = $tqTools; Text = '完整路徑' }
            @{ Entry = "$tqTools\"; Text = '完整路徑，結尾有反斜線' }
            @{ Entry = $tqTools.ToUpperInvariant(); Text = '完整路徑，大小寫不同' }
            @{ Entry = $tqTools.Replace('\', '/'); Text = '完整路徑，用正斜線寫（C:/…）' }
            @{ Entry = ($tqTools.Replace('\', '/') + '/'); Text = '完整路徑，用正斜線寫，結尾有斜線' }
        )
        foreach ($c in $tqForms) {
            # 查詢期限（60 秒）從第一次收結果起算、整支腳本共用；這裡連續測好幾種寫法，每次重新計時，電腦很忙時後面的才不會被當成逾時
            $script:queryDeadline = $null
            if (Test-Path -LiteralPath $toolMark) { Remove-Item -LiteralPath $toolMark -Force }
            $env:Path = "$($c.Entry);$sysPath"
            $script:PccToolQuerySkipped = New-Object System.Collections.Generic.List[object]
            $tq = Start-PccToolQuery 'pcc-sub-tool' @(); $tqPath = Get-PccToolQuery $tq
            Assert ($tq -and $script:PccToolQuerySkipped.Count -eq 0 -and (Test-Path -LiteralPath $toolMark)) "工具在目前資料夾底下的子資料夾、該子資料夾以完整路徑列在 PATH 時照常執行（$($c.Text)；執行位置：$tqPath）"
        }
        # PATH 同時有「.」和目前資料夾的完整路徑：程式來自該資料夾時照常執行（完整路徑項目本來就會找到它）
        if (Test-Path -LiteralPath $toolMark) { Remove-Item -LiteralPath $toolMark -Force }
        $env:Path = ".;$tqX;$sysPath"
        $script:PccToolQuerySkipped = New-Object System.Collections.Generic.List[object]
        $script:queryDeadline = $null
        $tq = Start-PccToolQuery 'pcc-cwd-tool' @(); [void](Get-PccToolQuery $tq)
        Assert ($tq -and $script:PccToolQuerySkipped.Count -eq 0 -and (Test-Path -LiteralPath $toolMark)) 'PATH 同時有「.」和目前資料夾的完整路徑時，該資料夾裡的程式照常執行'
        # 比對 PATH 項目的函式（只比對字串）：引號、前後空白、結尾反斜線、大小寫、. 與 .. 都視為同一個資料夾
        $exeT = Join-Path $tqTools 'pcc-sub-tool.cmd'
        $same = @("`"$tqTools`"", "`"$tqTools\`"", " $tqTools ", "$tqTools\", "$tqTools\\", $tqTools.ToUpperInvariant(), $tqTools.ToLowerInvariant(), "$tqTools\.", "$tqX\other\..\tools")
        $bad = @($same | Where-Object { -not (Test-PccToolQueryOnPath $exeT "C:\pcc-nowhere;;$_;relbin") })
        Assert ($bad.Count -eq 0) "PATH 項目帶引號、前後空白、結尾反斜線、大小寫不同、含 . 或 .. 時，仍視為同一個資料夾（不符：$($bad -join ' | ')）"
        $notSame = @('', '.', 'tools', '.\tools', ($tqTools.Substring(0, 2) + 'tools'), $tqTools.Substring(2), $tqX, "$tqTools\deeper", "$tqTools-2")
        $bad = @($notSame | Where-Object { Test-PccToolQueryOnPath $exeT $_ })
        Assert ($bad.Count -eq 0) "相對或不完整的 PATH 項目、上層資料夾、其他資料夾都不算（誤判：$($bad -join ' | ')）"
        # 正斜線寫的完整路徑項目（C:/tools/bin）也是絕對路徑，比對前把 / 換成 \；沒有磁碟代號的（/foo）、相對的（./tools、tools/）、C:tools/ 仍然不算
        $fwd = $tqTools.Replace('\', '/'); $fwdX = $tqX.Replace('\', '/')
        $bad = @(@($fwd, "$fwd/", "`"$fwd`"", " $fwd ", "$fwdX\tools", "$fwdX/other/../tools", $fwd.ToUpperInvariant()) | Where-Object { -not (Test-PccToolQueryOnPath $exeT "C:\pcc-nowhere;relbin;$_") })
        Assert ($bad.Count -eq 0) "PATH 項目是正斜線寫的完整路徑時，視為同一個資料夾（不符：$($bad -join ' | ')）"
        $bad = @(@($fwd.Substring(2), "/$fwd", './tools', 'tools/', ($fwd.Substring(0, 2) + 'tools/'), "$fwd/deeper", $fwdX) | Where-Object { Test-PccToolQueryOnPath $exeT $_ })
        Assert ($bad.Count -eq 0) "正斜線寫的相對或不完整項目（/foo、./tools、tools/、C:tools/）、上層與其他資料夾都不算（誤判：$($bad -join ' | ')）"
        Assert (-not (Test-PccToolQueryOnPath '\\127.0.0.1\share\bin\t.exe' '//127.0.0.1/share/bin')) '正斜線只放行磁碟代號開頭的寫法；//主機/分享 不算（只比對字串）'
        # UNC 的 PATH 項目也是完整路徑（使用者自己放進 PATH 的）；這裡只比對字串，不存取網路
        Assert ((Test-PccToolQueryOnPath '\\127.0.0.1\share\bin\t.exe' 'C:\x;\\127.0.0.1\SHARE\bin\') -and -not (Test-PccToolQueryOnPath '\\127.0.0.1\share\bin\t.exe' 'C:\x;\\127.0.0.1\share')) 'UNC 的 PATH 項目用同樣的方式比對（只比對字串）'
        # 整支腳本：PATH 含「.」、目前資料夾有假的 npm → 不執行；JSON 與文字輸出都註明，npm 快取改用預設位置。
        # PATH 只留「.」與系統資料夾，LOCALAPPDATA 換成測試資料夾，所以不會執行這台電腦上真的工具
        if (Test-Path -LiteralPath $toolMark) { Remove-Item -LiteralPath $toolMark -Force }
        $tqFromFake = Join-Path $work 'npm-cache-from-fake'; New-Item -ItemType Directory -Path $tqFromFake | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $tqFromFake 'big.bin'), (New-Object byte[] (2MB)))
        foreach ($d in $tqX, $tqTools) { [IO.File]::WriteAllText((Join-Path $d 'npm.cmd'), "@echo ran>>`"$toolMark`"`r`n@echo $tqFromFake`r`n") }
        $tqLocal = Join-Path $work 'tq-local'; New-Item -ItemType Directory -Path (Join-Path $tqLocal 'npm-cache') | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $tqLocal 'npm-cache\big.bin'), (New-Object byte[] (2MB)))
        # 目前資料夾裡的 docker 也一樣不執行（dockerStatus 是 not-run，和「沒有安裝」分開）
        [IO.File]::WriteAllText((Join-Path $tqX 'docker.cmd'), "@echo ran>>`"$toolMark`"`r`n")
        $tqSession = Join-Path $work 'tq-session'; New-Item -ItemType Directory -Path $tqSession | Out-Null
        $env:Path = ".;$sysPath"; $env:LOCALAPPDATA = $tqLocal
        # Temp 也換成空的測試資料夾：下面會跑整支腳本好幾次，不需要每次都走訪這台電腦真正的 Temp
        $tqTemp = Join-Path $work 'tq-temp'; New-Item -ItemType Directory -Path $tqTemp | Out-Null; $env:TEMP = $tqTemp; $env:TMP = $tqTemp
        $tqOut = Run 'scan-cleanup-targets.ps1' @('-SessionDir', $tqSession)
        $tqJson = Read-PccJson (Join-Path $tqSession 'cleanup-targets.json')
        $tqSkip = @($tqJson.toolQueriesSkipped | Where-Object { $_.Name -eq 'npm' })
        $tqNpm = @($tqJson.targets | Where-Object { $_.Id -eq 'npm-cache' })
        Assert ($tqSkip.Count -eq 1 -and $tqSkip[0].Reason -eq 'relative-path' -and -not (Test-Path -LiteralPath $toolMark)) "整支腳本：PATH 含「.」時，目前資料夾裡的 npm 沒有執行，記在 toolQueriesSkipped（$(@($tqJson.toolQueriesSkipped | ForEach-Object { "$($_.Name)=$($_.Reason)" }) -join ', ')）"
        Assert ($tqOut -match '沒有執行 npm' -and $tqNpm.Count -eq 1 -and $tqNpm[0].Name -match '查詢指令沒有執行' -and $tqNpm[0].Path -eq (Join-Path $tqLocal 'npm-cache')) "文字輸出註明沒有執行，npm 快取改用預設位置（$(@($tqNpm | ForEach-Object { "$($_.Name) $($_.Path)" }) -join ', ')）"
        Assert ($tqJson.dockerStatus -eq 'not-run' -and $null -eq $tqJson.docker -and @($tqJson.toolQueriesSkipped | Where-Object { $_.Name -eq 'docker' }).Count -eq 1 -and $tqOut -match '沒有執行 docker' -and $tqOut -notmatch 'Docker: ') "目前資料夾裡的 docker 沒有執行時 dockerStatus 是 not-run（$($tqJson.dockerStatus)）"
        # 整支腳本（回歸）：同一個目前資料夾，npm 在底下的子資料夾、該子資料夾以完整路徑列在 PATH → 照常執行，npm 快取用查到的位置
        $tqSession2 = Join-Path $work 'tq-session2'; New-Item -ItemType Directory -Path $tqSession2 | Out-Null
        # 假的 docker：印出一列「Images|工作目錄|第 4 個參數」，用來確認 docker 的查詢和其他查詢用同樣的方式執行
        [IO.File]::WriteAllText((Join-Path $tqTools 'docker.cmd'), "@echo Images^|%CD%^|%4`r`n")
        $env:Path = "$tqTools;$sysPath"
        $tqOut2 = Run 'scan-cleanup-targets.ps1' @('-SessionDir', $tqSession2)
        $tqJson2 = Read-PccJson (Join-Path $tqSession2 'cleanup-targets.json')
        $tqNpm2 = @($tqJson2.targets | Where-Object { $_.Id -eq 'npm-cache' })
        Assert (@($tqJson2.toolQueriesSkipped).Count -eq 0 -and $tqOut2 -notmatch '沒有執行' -and (Test-Path -LiteralPath $toolMark) -and $tqNpm2.Count -eq 1 -and $tqNpm2[0].Name -match 'npm config get cache' -and $tqNpm2[0].Path -eq $tqFromFake) "整支腳本：工具在目前資料夾底下、但所在資料夾以完整路徑列在 PATH 時照常執行，npm 快取用查到的位置（$(@($tqNpm2 | ForEach-Object { "$($_.Name) $($_.Path)" }) -join ', ')）"
        # docker 的查詢：工作目錄在系統資料夾（不是目前資料夾），含 | 的 --format 參數整個傳給程式（.cmd 經 cmd.exe 執行時加引號）
        $tqDocker = @($tqJson2.docker | Where-Object { $_ })
        Assert ($tqDocker.Count -eq 1 -and $tqDocker[0].Type -eq 'Images' -and "$($tqDocker[0].Size)".TrimEnd('\') -eq $env:SystemRoot.TrimEnd('\') -and $tqDocker[0].Reclaimable -eq '"{{.Type}}' -and $tqOut2 -match 'Docker:') "docker 的查詢和其他查詢用同樣的方式執行：工作目錄在系統資料夾，--format 參數完整傳入（$(@($tqDocker | ForEach-Object { "$($_.Type) $($_.Size) $($_.Reclaimable)" }) -join ', ')）"
        Assert ($tqJson2.dockerStatus -eq 'ok') "docker 有回傳用量時 dockerStatus 是 ok（$($tqJson2.dockerStatus)）"
        # docker 有安裝但沒有啟動：docker system df 回傳非零。這不是掃描失敗：用桌面版的方式執行，結束代碼仍要是 0，其他項目完整
        [IO.File]::WriteAllText((Join-Path $tqTools 'docker.cmd'), "@echo error during connect 1>&2`r`n@exit /b 1`r`n")
        $tqSession3 = Join-Path $work 'tq-session3'
        $tq3 = RunWrapped 'scan-cleanup-targets.ps1' "-SessionDir '$tqSession3'"
        $tqJson3 = Read-PccJson (Join-Path $tqSession3 'cleanup-targets.json')
        $ids2 = @($tqJson2.targets | ForEach-Object { $_.Id } | Sort-Object) -join ','; $ids3 = @($tqJson3.targets | ForEach-Object { $_.Id } | Sort-Object) -join ','
        Assert ($tq3.Code -eq 0) "docker 查詢失敗時，用桌面版的方式執行，結束代碼仍是 0（$($tq3.Code)）"
        Assert ($ids3 -and $ids3 -eq $ids2 -and $null -ne $tqJson3.recycleBin) "docker 查詢失敗時其他項目完整（$ids3）"
        Assert ($tqJson3.dockerStatus -eq 'no-result' -and $null -eq $tqJson3.docker -and $tq3.Output -match 'Docker: 有安裝，但查不到用量' -and $tq3.Output -notmatch 'ERROR:') "docker 查詢失敗時 dockerStatus 是 no-result，文字輸出說明沒有結果、不當成錯誤（$($tqJson3.dockerStatus)）"
        # PATH 裡沒有 docker：PATH 只留一個空資料夾（GitHub 的 Windows runner 把 docker.exe 放在 System32，不能留系統資料夾）
        $env:Path = $tqTemp; $tqSession4 = Join-Path $work 'tq-session4'
        $tq4 = RunWrapped 'scan-cleanup-targets.ps1' "-SessionDir '$tqSession4' -SkipToolQueries -Lang en"
        $tqJson4 = Read-PccJson (Join-Path $tqSession4 'cleanup-targets.json')
        # 只看 Docker 那一行：使用者資料夾裡的連結名稱在中文系統上本來就是中文
        $tq4Docker = "$(@($tq4.Output -split "`r?`n" | Where-Object { $_ -match '^Docker: ' })[0])"
        Assert ($tq4.Code -eq 0 -and $tqJson4.dockerStatus -eq 'not-installed' -and $null -eq $tqJson4.docker -and $tq4Docker -match 'not installed' -and $tq4Docker -notmatch '[\u4e00-\u9fff]') "PATH 裡沒有 docker 時 dockerStatus 是 not-installed，英文說明沒有中文（$($tqJson4.dockerStatus)；$tq4Docker）"
        # docker 沒有回應：超過時限就放棄，不會一直等（假程式 8 秒後自己結束）
        [IO.File]::WriteAllText((Join-Path $tqTools 'docker.cmd'), "@`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -Command Start-Sleep 8`r`n@echo Images^|1GB^|1GB`r`n")
        $sw = [Diagnostics.Stopwatch]::StartNew(); $slow = @(Get-PccToolQueryDockerUsage (Join-Path $tqTools 'docker.cmd') -TimeoutSeconds 1); $sw.Stop()
        Assert ($slow.Count -eq 0 -and $sw.Elapsed.TotalSeconds -lt 6) "docker 沒有回應時，超過時限就當成沒有結果（$([math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒）"
    } finally { Pop-Location; [Environment]::CurrentDirectory = $oldCwd; $env:Path = $oldPath; $env:LOCALAPPDATA = $oldLocal; $env:TEMP = $oldTemp; $env:TMP = $oldTmp; $script:PccToolQuerySkipped = $null }

    Write-Host '== scan-dev-artifacts：AI 工作區、映像、開發產物 =='
    $dev = Join-Path $work 'dev'
    $rs = Join-Path $dev 'code\rs-proj'; New-Item -ItemType Directory -Path (Join-Path $rs 'target\debug') | Out-Null
    '[package]' | Set-Content (Join-Path $rs 'Cargo.toml'); [IO.File]::WriteAllBytes((Join-Path $rs 'target\debug\app.bin'), (New-Object byte[] (2MB)))
    $web = Join-Path $dev 'code\web'; New-Item -ItemType Directory -Path (Join-Path $web 'node_modules\a\node_modules\b'), (Join-Path $web 'dist') | Out-Null
    '{}' | Set-Content (Join-Path $web 'package.json'); '{}' | Set-Content (Join-Path $web 'package-lock.json')
    [IO.File]::WriteAllBytes((Join-Path $web 'node_modules\a\node_modules\b\x.js'), (New-Object byte[] (1MB))); 'x' | Set-Content (Join-Path $web 'dist\app.js')
    $nolock = Join-Path $dev 'code\nolock'; New-Item -ItemType Directory -Path (Join-Path $nolock 'node_modules') | Out-Null; '{}' | Set-Content (Join-Path $nolock 'package.json'); 'x' | Set-Content (Join-Path $nolock 'node_modules\y.js')
    $py = Join-Path $dev 'code\py'; New-Item -ItemType Directory -Path (Join-Path $py '.venv'), (Join-Path $py '__pycache__') | Out-Null; 'home = x' | Set-Content (Join-Path $py '.venv\pyvenv.cfg'); 'x' | Set-Content (Join-Path $py '__pycache__\m.pyc')
    # 使用者自己的 build、target 資料夾（沒有專案檔佐證）不能被當成建置產物
    $userDirs = Join-Path $dev 'code\Users\fake\Documents'; New-Item -ItemType Directory -Path (Join-Path $userDirs 'build'), (Join-Path $userDirs 'target') | Out-Null; 'keep' | Set-Content (Join-Path $userDirs 'build\notes.txt')
    # Python 安裝與 conda 環境裡的 __pycache__ 是安裝的一部分，不列出
    $pyHome = Join-Path $dev 'code\pyhome'; $condaEnv = Join-Path $dev 'code\condaenv'
    New-Item -ItemType Directory -Path (Join-Path $pyHome 'Lib\__pycache__'), (Join-Path $condaEnv 'conda-meta'), (Join-Path $condaEnv 'pkgs\__pycache__') | Out-Null
    '' | Set-Content (Join-Path $pyHome 'python.exe'); 'x' | Set-Content (Join-Path $pyHome 'Lib\__pycache__\a.pyc'); 'x' | Set-Content (Join-Path $condaEnv 'pkgs\__pycache__\b.pyc')
    # 旁邊沒有 package.json 的 node_modules（例如 Node.js 安裝資料夾）與 Electron 程式 resources\app 裡的 node_modules 是程式的一部分，不列出
    $nodeHome = Join-Path $dev 'code\nodejs'; $electronApp = Join-Path $dev 'code\PortableApp\resources\app'
    New-Item -ItemType Directory -Path (Join-Path $nodeHome 'node_modules\npm'), (Join-Path $electronApp 'node_modules\dep') | Out-Null
    '' | Set-Content (Join-Path $nodeHome 'node.exe'); 'x' | Set-Content (Join-Path $nodeHome 'node_modules\npm\i.js'); '{}' | Set-Content (Join-Path $electronApp 'package.json'); 'x' | Set-Content (Join-Path $electronApp 'node_modules\dep\i.js')
    # 稀疏映像：名目 200 MB，實際幾乎不佔空間
    $img = Join-Path $dev 'code\images\usb.img'; New-Item -ItemType Directory -Path (Split-Path $img) | Out-Null
    $fs = [IO.File]::Create($img); $fs.Close(); & fsutil sparse setflag $img | Out-Null
    $fs = [IO.File]::OpenWrite($img); $fs.SetLength(200MB); $fs.Close()
    # 假的 Claude Code 暫存：一個舊 session（有標題），一個最近還在寫入的 session
    $ctemp = Join-Path $dev 'ctemp'; $cproj = Join-Path $dev 'cprojects\D--Code-fake'
    $sidOld = '11111111-2222-3333-4444-555555555555'; $sidNew = '66666666-7777-8888-9999-000000000000'
    $oldScratch = Join-Path $ctemp "abcdef0123456789\$sidOld\scratchpad\exp1\target"; New-Item -ItemType Directory -Path $oldScratch, (Join-Path $ctemp "abcdef0123456789\$sidNew\scratchpad"), $cproj | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $oldScratch 'big.bin'), (New-Object byte[] (3MB))); (Get-Item (Join-Path $oldScratch 'big.bin')).LastWriteTime = (Get-Date).AddDays(-5)
    [IO.File]::WriteAllBytes((Join-Path $ctemp "abcdef0123456789\$sidNew\scratchpad\new.bin"), (New-Object byte[] (2MB)))
    # 舊 session 的 scratchpad 裡也有稀疏映像（名目 250 MB）：session 大小要用實際佔用
    $csImg = Join-Path $ctemp "abcdef0123456789\$sidOld\scratchpad\img\disk.img"; New-Item -ItemType Directory -Path (Split-Path $csImg) | Out-Null
    $fs = [IO.File]::Create($csImg); $fs.Close(); & fsutil sparse setflag $csImg | Out-Null; $fs = [IO.File]::OpenWrite($csImg); $fs.SetLength(250MB); $fs.Close(); (Get-Item $csImg).LastWriteTime = (Get-Date).AddDays(-5)
    $jl = Join-Path $cproj "$sidOld.jsonl"
    [IO.File]::WriteAllText($jl, '{"type":"user","cwd":"D:\\Code\\fake"}' + "`n" + '{"type":"custom-title","customTitle":"\u5047\u7684 session","sessionId":"x"}' + "`n", (New-Object Text.UTF8Encoding $false))
    (Get-Item $jl).LastWriteTime = (Get-Date).AddDays(-5)
    # 假的 Codex 任務：work 底下有稀疏映像
    $codex = Join-Path $dev 'codex'; $cimg = Join-Path $codex '2026-01-01\task-a\work\disk.img'; New-Item -ItemType Directory -Path (Split-Path $cimg), (Join-Path $codex '2026-01-01\task-a\outputs') | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $codex '2026-01-01\task-a\outputs\r.txt'), (New-Object byte[] (2MB)))
    $fs = [IO.File]::Create($cimg); $fs.Close(); & fsutil sparse setflag $cimg | Out-Null; $fs = [IO.File]::OpenWrite($cimg); $fs.SetLength(300MB); $fs.Close()
    # Codex 任務裡有 git 專案（只有本機的提交）：不能建議整個刪除
    $cRepo = Join-Path $codex '2026-01-01\task-a\repo'; New-Item -ItemType Directory -Path (Join-Path $cRepo '.git'), (Join-Path $cRepo 'node_modules\pkg\.git') -Force | Out-Null
    'ref: refs/heads/main' | Set-Content (Join-Path $cRepo '.git\HEAD'); '{}' | Set-Content (Join-Path $cRepo 'package.json'); 'x' | Set-Content (Join-Path $cRepo 'node_modules\m.js')
    # 同一個任務裡另有 bare repo（HEAD + objects + refs）、worktree（.git 是檔案）、.git 是 junction 的專案，以及 10 MB 的小稀疏檔
    $taskA = Join-Path $codex '2026-01-01\task-a'
    New-Item -ItemType Directory -Path (Join-Path $taskA 'mirror.git\objects'), (Join-Path $taskA 'mirror.git\refs'), (Join-Path $taskA 'wt'), (Join-Path $taskA 'linked') | Out-Null
    # 只看名稱判斷，不讀 .git 裡的檔案內容：config 寫什麼都不影響（mirror.git 的 config 故意寫 bare = false）
    'ref: refs/heads/main' | Set-Content (Join-Path $taskA 'mirror.git\HEAD'); "[core]`n	bare = false" | Set-Content (Join-Path $taskA 'mirror.git\config')
    # 有 index 檔的是有工作目錄的 git 資料夾（例如 Claude Code 的內部快照），不算 bare 專案（config 故意寫 bare = true）
    New-Item -ItemType Directory -Path (Join-Path $taskA 'snap\objects'), (Join-Path $taskA 'snap\refs') | Out-Null; 'ref: refs/heads/main' | Set-Content (Join-Path $taskA 'snap\HEAD'); "[core]`n	bare = true" | Set-Content (Join-Path $taskA 'snap\config'); 'x' | Set-Content (Join-Path $taskA 'snap\index')
    "gitdir: $cRepo\.git\worktrees\wt" | Set-Content (Join-Path $taskA 'wt\.git')
    New-Item -ItemType Junction -Path (Join-Path $taskA 'linked\.git') -Target (Join-Path $cRepo '.git') | Out-Null
    $smallSparse = Join-Path $taskA 'work\small.bin'; $fs = [IO.File]::Create($smallSparse); $fs.Close(); & fsutil sparse setflag $smallSparse | Out-Null; $fs = [IO.File]::OpenWrite($smallSparse); $fs.SetLength(10MB); $fs.Close()
    # 讀不到的資料夾（拒絕目前使用者讀取，測試結束前還原）：不能確定裡面沒有 git 專案
    $taskB = Join-Path $codex '2026-01-01\task-b'; $locked = Join-Path $taskB 'locked'; New-Item -ItemType Directory -Path $locked | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $taskB 'out.bin'), (New-Object byte[] (2MB)))
    $mySid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls $locked /deny "*${mySid}:(OI)(CI)(RX)" | Out-Null
    # Rust 專案 target 裡的稀疏映像：建置產物的大小也要用實際佔用
    $rsImg = Join-Path $rs 'target\x86\disk.img'; New-Item -ItemType Directory -Path (Split-Path $rsImg) | Out-Null
    $fs = [IO.File]::Create($rsImg); $fs.Close(); & fsutil sparse setflag $rsImg | Out-Null; $fs = [IO.File]::OpenWrite($rsImg); $fs.SetLength(200MB); $fs.Close()
    # git 專案與 worktree 裡的產物交給 scan-git-projects.ps1：用假的 .git 資料夾與 worktree 的 .git 檔模擬（不需要 git）
    $fakeRepo = Join-Path $dev 'code\repo'; $wtOpen = Join-Path $fakeRepo '.claude\worktrees\wt-open'
    New-Item -ItemType Directory -Path (Join-Path $fakeRepo '.git'), (Join-Path $fakeRepo 'node_modules'), (Join-Path $wtOpen 'target') | Out-Null
    'ref: refs/heads/main' | Set-Content (Join-Path $fakeRepo '.git\HEAD'); '{}' | Set-Content (Join-Path $fakeRepo 'package.json'); 'x' | Set-Content (Join-Path $fakeRepo 'node_modules\z.js')
    "gitdir: $fakeRepo\.git\worktrees\wt-open" | Set-Content (Join-Path $wtOpen '.git')
    '[package]' | Set-Content (Join-Path $wtOpen 'Cargo.toml'); [IO.File]::WriteAllBytes((Join-Path $wtOpen 'target\t.bin'), (New-Object byte[] (1MB)))
    # git 專案裡的各種產物一律列出並標出所屬專案（scan-git-projects.ps1 也可能列出一部分，由報告依路徑合併）
    New-Item -ItemType Directory -Path (Join-Path $fakeRepo 'dist') | Out-Null; 'x' | Set-Content (Join-Path $fakeRepo 'dist\app.js')
    # 專案裡面有名為 Desktop 的資料夾
    $deskApp = Join-Path $fakeRepo 'apps\Desktop'; New-Item -ItemType Directory -Path (Join-Path $deskApp 'target') | Out-Null; '[package]' | Set-Content (Join-Path $deskApp 'Cargo.toml'); 'x' | Set-Content (Join-Path $deskApp 'target\t.bin')
    # 專案資料夾本身在名為 Temp 的資料夾裡
    $tempRepo = Join-Path $dev 'code\Temp\other'; New-Item -ItemType Directory -Path (Join-Path $tempRepo '.git'), (Join-Path $tempRepo 'node_modules') | Out-Null; '{}' | Set-Content (Join-Path $tempRepo 'package.json'); 'x' | Set-Content (Join-Path $tempRepo 'node_modules\t.js')
    # 回歸：scan-git-projects.ps1 不會列出的位置（同名資料夾 vendor／deps 底下、.cache、venv 底下、深度超過 8），這裡一定要列出
    $proj5 = Join-Path $dev 'code\proj5'; New-Item -ItemType Directory -Path (Join-Path $proj5 '.git'), (Join-Path $proj5 'deps\rustlib\target'), (Join-Path $proj5 'vendor\webui\node_modules') | Out-Null
    'module x' | Set-Content (Join-Path $proj5 'go.mod'); '[package]' | Set-Content (Join-Path $proj5 'deps\rustlib\Cargo.toml'); 'x' | Set-Content (Join-Path $proj5 'deps\rustlib\target\t.bin')
    '{}' | Set-Content (Join-Path $proj5 'vendor\webui\package.json'); 'x' | Set-Content (Join-Path $proj5 'vendor\webui\node_modules\t.js')
    $regRepos = @((Join-Path $dev 'code\.cache\r1'), (Join-Path $dev 'code\venv\r5'), (Join-Path $dev 'code\a\b\c\d\e\f\g\r2'))
    foreach ($rr in $regRepos) { New-Item -ItemType Directory -Path (Join-Path $rr '.git'), (Join-Path $rr 'node_modules') -Force | Out-Null; '{}' | Set-Content (Join-Path $rr 'package.json'); 'x' | Set-Content (Join-Path $rr 'node_modules\t.js') }
    # -ClaudeProjectsDir 底下的連結（指到測試資料夾裡另一個位置）不跟進：連結裡的 .jsonl 不能被拿來當 session 的標題與專案
    $cprojOutside = Join-Path $dev 'cproj-outside'; New-Item -ItemType Directory -Path $cprojOutside | Out-Null
    [IO.File]::WriteAllText((Join-Path $cprojOutside "$sidNew.jsonl"), '{"type":"user","cwd":"D:\\Code\\outside"}' + "`n" + '{"type":"custom-title","customTitle":"outside-title","sessionId":"x"}' + "`n", (New-Object Text.UTF8Encoding $false))
    New-Item -ItemType Junction -Path (Join-Path (Split-Path $cproj) 'A-linked-project') -Target $cprojOutside | Out-Null
    # 一個工作目錄在 Rust 專案裡的程序（測試自己啟動、結束後關閉），用來測「使用中」
    $holder = Start-Process -FilePath $ps -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 120' -WorkingDirectory $rs -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 800
    $snap = { @(Get-ChildItem -LiteralPath $dev -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n" }
    $before = & $snap
    $devSession = Join-Path $work 'dev-session'
    try {
        $devOut = Run 'scan-dev-artifacts.ps1' @('-SessionDir', $devSession, '-Roots', (Join-Path $dev 'code'), '-MinImageMB', '100', '-MinItemMB', '0', '-RecentHours', '24', '-ClaudeTempDir', $ctemp, '-ClaudeProjectsDir', (Split-Path $cproj), '-CodexDirs', $codex, '-SkipAppCaches')
        $devCode = $LASTEXITCODE
    } finally { try { Stop-Process -Id $holder.Id -ErrorAction SilentlyContinue } catch { }; & icacls $locked /remove:d "*$mySid" | Out-Null }
    $after = & $snap
    $da = Read-PccJson (Join-Path $devSession 'dev-artifacts.json')
    Assert ($devCode -eq 0 -and $null -ne $da) "scan-dev-artifacts 正常結束並產生 dev-artifacts.json（結束代碼 $devCode）"
    Assert ($before -eq $after) '掃描前後測試資料夾的檔案（含 .git）完全沒有變動'
    $byPath = @{}; foreach ($i in $da.items) { $byPath[$i.Path.TrimEnd('\').ToLowerInvariant()] = $i }
    $get = { param($p) $byPath[$p.TrimEnd('\').ToLowerInvariant()] }
    $t1 = & $get (Join-Path $rs 'target')
    Assert ($t1 -and $t1.Kind -eq 'rust-target' -and $t1.Bytes -eq 2MB -and $t1.Risk -eq 'A') 'Rust target（有 Cargo.toml）被找到且大小正確'
    Assert ($t1 -and $t1.InUse -and (@($t1.InUseReasons) -join ' ') -match "PID $($holder.Id)") "工作目錄在專案裡的程序被偵測為使用中（$(@($t1.InUseReasons) -join '; ')）"
    $nm = & $get (Join-Path $web 'node_modules')
    Assert ($nm -and $nm.Bytes -eq 1MB -and $nm.Risk -eq 'A' -and -not (& $get (Join-Path $web 'node_modules\a\node_modules'))) 'node_modules 只算最外層，有 lockfile 為 A'
    Assert ((& $get (Join-Path $nolock 'node_modules')).Risk -eq 'B') '沒有 lockfile 的 node_modules 是 B'
    Assert ((& $get (Join-Path $py '.venv')).Kind -eq 'python-venv' -and (& $get (Join-Path $py '__pycache__')).Kind -eq 'pycache') '找到 venv 與 __pycache__'
    Assert ((& $get (Join-Path $web 'dist')).Kind -eq 'build-output') '有 package.json 的 dist 被列為建置輸出'
    Assert (-not (& $get (Join-Path $userDirs 'build')) -and -not (& $get (Join-Path $userDirs 'target'))) '沒有專案檔佐證的 build／target 不列出'
    Assert (-not (& $get (Join-Path $pyHome 'Lib\__pycache__')) -and -not (& $get (Join-Path $condaEnv 'pkgs\__pycache__'))) 'Python 安裝與 conda 環境裡的 __pycache__ 不列出'
    $im = & $get $img
    Assert ($im -and $im.Extra.nominalBytes -eq 200MB -and $im.Bytes -lt 10MB -and $im.Extra.sparse) "稀疏映像分開名目大小與實際佔用（實際 $($im.Bytes)）"
    $cs = & $get (Join-Path $ctemp "abcdef0123456789\$sidOld")
    Assert ($cs -and $cs.Kind -eq 'claude-session' -and $cs.Extra.title -eq '假的 session' -and $cs.Project -eq 'D:\Code\fake' -and -not $cs.InUse) "Claude session 取得標題與專案，舊 session 不是使用中（$($cs.Name)）"
    Assert (@($cs.Extra.largestFolders).Count -ge 1 -and $cs.Extra.largestFolders[0].Path -like '*exp1') 'Claude session 列出 scratchpad 底下最大的資料夾'
    $csNew = & $get (Join-Path $ctemp "abcdef0123456789\$sidNew")
    Assert ($csNew -and $csNew.InUse) '最近有寫入的 session 標成使用中'
    Assert ($csNew -and "$($csNew.Extra.title)" -ne 'outside-title' -and "$($csNew.Project)" -ne 'D:\Code\outside') "-ClaudeProjectsDir 底下的 junction 不跟進，連結裡的 .jsonl 沒有被讀（標題：$($csNew.Extra.title)）"
    $ct2 = & $get (Join-Path $codex '2026-01-01\task-a')
    $cim = & $get $cimg
    Assert ($ct2 -and $ct2.Kind -eq 'codex-task' -and $cim -and $cim.Extra.nominalBytes -eq 300MB) 'Codex 任務與裡面的映像都列出'
    Assert (@($da.items | Where-Object { -not $_.Method -or -not @($_.CheckBefore).Count -or $_.Risk -notin 'A', 'B', 'C' }).Count -eq 0) '每一項都有建議做法、刪除前確認事項與風險等級'
    # git 專案裡的產物一律列出，標出所屬的最外層專案；不預測 scan-git-projects.ps1 會列出哪些，所以不會兩邊都漏
    $nmRepo = & $get (Join-Path $fakeRepo 'node_modules'); $wtT = & $get (Join-Path $wtOpen 'target'); $dkT = & $get (Join-Path $deskApp 'target')
    Assert ($nmRepo -and $nmRepo.InGitRepo -and $nmRepo.GitRepo -eq $fakeRepo -and $wtT -and $wtT.InGitRepo -and $wtT.GitRepo -eq $fakeRepo -and $dkT -and $dkT.InGitRepo) 'git 專案與 worktree 裡的產物也列出，標 InGitRepo 與最外層專案 GitRepo'
    Assert ((& $get (Join-Path $fakeRepo 'dist')).Kind -eq 'build-output' -and (& $get (Join-Path $tempRepo 'node_modules')).InGitRepo) 'dist 與 Temp 底下專案的產物都列出'
    $regPaths = @((Join-Path $proj5 'deps\rustlib\target'), (Join-Path $proj5 'vendor\webui\node_modules')) + @($regRepos | ForEach-Object { Join-Path $_ 'node_modules' })
    $regMiss = @($regPaths | Where-Object { $r = & $get $_; -not ($r -and $r.InGitRepo) })
    Assert ($regMiss.Count -eq 0) "vendor／deps 底下、.cache、venv 底下、深度超過 8 的 git 專案產物都有列出（漏掉：$($regMiss -join ', ')）"
    $gra = $da.gitRepoArtifacts; $nonRepo = & $get (Join-Path $web 'node_modules')
    Assert ($gra -and [int]$gra.count -ge 9 -and @($gra.items | Where-Object { $_.Path -eq (Join-Path $wtOpen 'target') -and $_.GitRepo -eq $fakeRepo }).Count -eq 1 -and $nonRepo -and -not $nonRepo.InGitRepo) "gitRepoArtifacts 列出 git 專案裡的全部產物（$($gra.count) 項），專案外的不標 InGitRepo"
    Assert (-not (& $get (Join-Path $nodeHome 'node_modules')) -and -not (& $get (Join-Path $electronApp 'node_modules'))) '旁邊沒有 package.json、或在 resources\app 裡的 node_modules 不列出'
    # AI 工作區的大小用實際佔用：裡面的稀疏映像不能用名目大小算
    Assert ($cs -and [int64]$cs.Bytes -lt 50MB -and [int64]$cs.Extra.sparseSavedBytes -ge 200MB) "Claude session 大小是實際佔用，不含稀疏映像的名目大小（$($cs.Bytes)）"
    Assert ($ct2 -and [int64]$ct2.Bytes -lt 50MB -and [int64]$ct2.Extra.sparseSavedBytes -ge 305MB) "Codex 任務大小是實際佔用，不含稀疏映像的名目大小（$($ct2.Bytes)）"
    $cg = $ct2.Extra.containsGitRepos
    Assert ($ct2 -and [int]$cg.count -eq 4 -and @($cg.paths) -contains 'repo' -and [int]$cg.bareCount -eq 1 -and [int]$cg.worktreeCount -eq 1 -and [int]$cg.linkCount -eq 1) "Codex 任務裡的 git 專案記在 Extra.containsGitRepos：一般、bare、worktree、.git 是 junction 各 1 個，node_modules 裡套件自帶的 .git、有 index 檔的 git 資料夾不算（只看名稱，不讀 config）（$(@($cg.repos | ForEach-Object { "$($_.kind):$($_.path)" }) -join ', ')）"
    Assert ($ct2 -and (@($ct2.CheckBefore) -join ' ') -match 'git worktree remove') 'worktree 的提醒是先用 git worktree remove'
    $tb = & $get $taskB
    Assert ($tb -and [int]$tb.Extra.unreadableDirs -ge 1 -and (@($tb.CheckBefore) -join ' ') -match '讀不到') "工作區有讀不到的資料夾時記在 Extra.unreadableDirs 並加警示（$($tb.Extra.unreadableDirs)）"
    Assert ($t1 -and [int64]$t1.Extra.sparseSavedBytes -ge 200MB) 'Rust target 裡的稀疏映像用實際佔用計算'
    Assert ($ct2 -and (@($ct2.CheckBefore) -join ' ') -match 'git' -and $ct2.Method -match '不要直接刪除整個資料夾') '有 git 專案的工作區要先確認推送，且不建議整個刪除'
    Assert ($cs -and [int]$cs.Extra.containsGitRepos.count -eq 0 -and $cs.Method -notmatch '不要直接刪除整個資料夾') '沒有 git 專案的 session 照常建議刪除 session 資料夾'
    # 巢狀項目不重複相加：Codex 任務已包含裡面的映像
    $sumTop = [int64]0; foreach ($k in $da.totals.byCategory.PSObject.Properties) { $sumTop += [int64]$k.Value.bytes }
    Assert ($sumTop -eq [int64]$da.totals.bytes) '各類合計相加等於總計'
    Assert ([int64]$da.totals.byCategory.'ai-workspace'.bytes -lt 50MB -and [int64]$da.totals.bytes -lt 100MB) "總計用實際佔用、沒有重複計算工作區裡的映像（AI 工作區 $($da.totals.byCategory.'ai-workspace'.bytes)，名目映像合計 550 MB）"
    $firstLine = ($devOut -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    Assert ($firstLine -match '合計' -and $devOut.Length -lt 5200) "文字輸出總計在最前面且不超過約 5000 字（$($devOut.Length) 字）"
    $devEnSession = Join-Path $work 'dev-session-en'
    $devOutEn = Run 'scan-dev-artifacts.ps1' @('-SessionDir', $devEnSession, '-Roots', (Join-Path $dev 'code'), '-MinImageMB', '100', '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches', '-IncludeGitRepos', '-Lang', 'en')
    Assert ($devOutEn -match 'total' -and $devOutEn -notmatch '[\u4e00-\u9fff]') '英文輸出沒有中文'
    $daEn = Read-PccJson (Join-Path $devEnSession 'dev-artifacts.json')
    Assert (@($daEn.items | Where-Object { $_.Path -eq (Join-Path $wtOpen 'target') -and $_.Kind -eq 'rust-target' }).Count -eq 1) '相容參數 -IncludeGitRepos 仍可使用，列出 worktree 裡的 Rust target'
    # 不在本機固定磁碟上的位置（UNC）不開啟，記在 skippedPaths
    $uncSession = Join-Path $work 'dev-session-unc'
    Run 'scan-dev-artifacts.ps1' @('-SessionDir', $uncSession, '-Roots', '\\127.0.0.1\nosuchshare\ABCDEF~1', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', '\\127.0.0.1\c$\pcc-test-codex', '-SkipAppCaches') | Out-Null
    $daUnc = Read-PccJson (Join-Path $uncSession 'dev-artifacts.json')
    Assert ($daUnc -and @($daUnc.skippedPaths).Count -eq 2 -and @($daUnc.walk).Count -eq 0 -and @($daUnc.items).Count -eq 0) "UNC 的 -Roots／-CodexDirs 不掃描，記在 skippedPaths（$(@($daUnc.skippedPaths).Count) 個）"
    # 程式自管位置（假的使用者資料夾裡的 ~\.codex、~\go）：git 專案裡的產物恢復判斷並列出（風險至少 B、加註），不在 git 專案裡的仍略過
    $fakeHome = Join-Path $dev 'home'
    $cxRepo = Join-Path $fakeHome '.codex\worktrees\a1b2\myrepo'; $goRepo = Join-Path $fakeHome 'go\src\github.com\me\web'; $cxTool = Join-Path $fakeHome '.codex\cache\tool'
    New-Item -ItemType Directory -Path (Join-Path $cxRepo 'node_modules'), (Join-Path $cxRepo 'target'), (Join-Path $goRepo '.GIT'), (Join-Path $goRepo 'node_modules'), (Join-Path $cxTool 'node_modules') -Force | Out-Null
    'gitdir: C:\nowhere\.git\worktrees\a1b2' | Set-Content (Join-Path $cxRepo '.git')
    foreach ($pp in $cxRepo, $goRepo, $cxTool) { '{}' | Set-Content (Join-Path $pp 'package.json'); 'x' | Set-Content (Join-Path $pp 'package-lock.json'); 'x' | Set-Content (Join-Path $pp 'node_modules\m.js') }
    '[package]' | Set-Content (Join-Path $cxRepo 'Cargo.toml'); 'x' | Set-Content (Join-Path $cxRepo 'target\t.bin')
    # 共用規則認得的產物（.NET 的 bin／obj）在程式自管位置：git 專案裡的照樣列出並加註，不在 git 專案裡的仍略過
    'x' | Set-Content (Join-Path $cxRepo 'app.csproj'); New-Item -ItemType Directory -Path (Join-Path $cxRepo 'obj'), (Join-Path $cxTool 'bin') | Out-Null
    'x' | Set-Content (Join-Path $cxRepo 'obj\o.bin'); 'x' | Set-Content (Join-Path $cxTool 'app.csproj'); 'x' | Set-Content (Join-Path $cxTool 'bin\t.dll')
    $zoneSession = Join-Path $work 'dev-session-zone'; $realProfile = $env:USERPROFILE
    try { $env:USERPROFILE = $fakeHome; Run 'scan-dev-artifacts.ps1' @('-SessionDir', $zoneSession, '-Roots', $fakeHome, '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches') | Out-Null }
    finally { $env:USERPROFILE = $realProfile }
    $daZ = Read-PccJson (Join-Path $zoneSession 'dev-artifacts.json')
    $zp = @{}; foreach ($i in @($daZ.items)) { $zp[$i.Path.ToLowerInvariant()] = $i }
    $zNm = $zp[(Join-Path $cxRepo 'node_modules').ToLowerInvariant()]; $zT = $zp[(Join-Path $cxRepo 'target').ToLowerInvariant()]; $zGo = $zp[(Join-Path $goRepo 'node_modules').ToLowerInvariant()]
    Assert ($zNm -and $zT -and $zGo -and $zNm.InGitRepo -and $zGo.InGitRepo -and $zGo.GitRepo -eq $goRepo) 'Codex worktree（.git 是檔案）與 ~\go\src（.GIT 資料夾，大小寫不同）裡的產物有列出'
    Assert ($zNm -and $zNm.Risk -eq 'B' -and $zT.Risk -eq 'B' -and $zNm.Extra.toolManagedLocation -and (@($zNm.CheckBefore)[0]) -match '程式自管位置') '程式自管位置裡 git 專案的產物風險至少 B 並加註'
    Assert ($daZ -and -not $zp.ContainsKey((Join-Path $cxTool 'node_modules').ToLowerInvariant()) -and [int64]$daZ.walk[0].toolManagedSkipped -ge 1) '程式自管位置裡不在 git 專案的 node_modules 仍略過'
    Assert ($zNm -and (@($zNm.CheckBefore)[0]) -match '其他程式或外掛自己的 git clone' -and (@($zNm.CheckBefore)[0]) -match '重新安裝') "程式自管位置的加註明講可能是其他程式或外掛的 git clone、刪除後可能要重新安裝（$(@($zNm.CheckBefore)[0])）"
    $zObj = $zp[(Join-Path $cxRepo 'obj').ToLowerInvariant()]
    Assert ($zObj -and $zObj.Kind -eq 'project-artifact' -and $zObj.Extra.artifactKind -eq '.NET' -and $zObj.Risk -eq 'B' -and $zObj.Extra.toolManagedLocation -and -not $zp.ContainsKey((Join-Path $cxTool 'bin').ToLowerInvariant())) '共用規則的產物在程式自管位置：git 專案裡的列出並加註，不在 git 專案裡的略過'
    Assert (@($daZ.gitRepoArtifacts.items | Where-Object { $_.Path -eq $zNm.Path -and $_.ToolManaged -eq $true }).Count -eq 1) 'gitRepoArtifacts 標出位於程式自管位置的項目（ToolManaged）'
    # 和 scan-git-projects.ps1 共用的產物規則（common.ps1 的 PccArtifactRules）：每一條規則各建一個專案（不是 git 專案），本腳本都要認得
    $rulesRoot = Join-Path $dev 'rules'; $ruleCases = New-Object System.Collections.Generic.List[object]; $ri = 0
    foreach ($r in $script:PccArtifactRules) {
        $ri++; $rp = Join-Path $rulesRoot ('r{0:d2}' -f $ri); $mk = @($r.markers)[0] -replace '\*', 'x'
        New-Item -ItemType Directory -Path (Join-Path $rp $r.name) -Force | Out-Null; 'x' | Set-Content (Join-Path $rp "$($r.name)\f.bin")
        if ($mk -eq 'ProjectSettings') { New-Item -ItemType Directory -Path (Join-Path $rp $mk) | Out-Null } else { 'x' | Set-Content (Join-Path $rp $mk) }
        $ruleCases.Add([pscustomobject]@{ Path = (Join-Path $rp $r.name); Kind = $r.kind; Name = $r.name })
    }
    # 名稱相同但旁邊沒有專案檔的資料夾不列（裡面真正的產物仍要找到）；有 pyvenv.cfg 的 .venv 維持原本的種類
    $noMk = Join-Path $rulesRoot 'nomarker'
    New-Item -ItemType Directory -Path (Join-Path $noMk 'bin'), (Join-Path $noMk 'obj'), (Join-Path $noMk 'vendor'), (Join-Path $noMk 'Library'), (Join-Path $noMk 'build\web\node_modules') -Force | Out-Null
    'x' | Set-Content (Join-Path $noMk 'bin\tool.exe'); '{}' | Set-Content (Join-Path $noMk 'build\web\package.json'); 'x' | Set-Content (Join-Path $noMk 'build\web\node_modules\i.js')
    $realVenv = Join-Path $rulesRoot 'pyreal'; New-Item -ItemType Directory -Path (Join-Path $realVenv '.venv') -Force | Out-Null
    'x' | Set-Content (Join-Path $realVenv 'requirements.txt'); 'home = C:\Python' | Set-Content (Join-Path $realVenv '.venv\pyvenv.cfg')
    $rulesSession = Join-Path $work 'dev-session-rules'
    $rulesOut = Run 'scan-dev-artifacts.ps1' @('-SessionDir', $rulesSession, '-Roots', $rulesRoot, '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches')
    $daR = Read-PccJson (Join-Path $rulesSession 'dev-artifacts.json')
    $rpBy = @{}; foreach ($i in @($daR.items)) { $rpBy[$i.Path.ToLowerInvariant()] = $i }
    $ruleMiss = @($ruleCases | Where-Object { -not $rpBy.ContainsKey($_.Path.ToLowerInvariant()) } | ForEach-Object { "$($_.Name)（$($_.Kind)）" })
    Assert ($daR -and $ruleCases.Count -ge 30 -and $ruleMiss.Count -eq 0) "PccArtifactRules 的每一條規則，scan-dev-artifacts 都認得（共 $($ruleCases.Count) 條；漏掉：$($ruleMiss -join ', ')）"
    $ruleBad = @($ruleCases | Where-Object { $it = $rpBy[$_.Path.ToLowerInvariant()]; $it -and $it.Kind -eq 'project-artifact' -and ($it.Extra.artifactKind -ne $_.Kind -or $it.Risk -ne 'B' -or -not $it.Method.Contains($script:PccArtifactRebuild[$_.Kind]) -or @($it.CheckBefore).Count -lt 1) } | ForEach-Object { "$($_.Name)（$($_.Kind)）" })
    Assert ($ruleBad.Count -eq 0) "依共用規則列出的產物：Kind 是 project-artifact、Extra.artifactKind 是規則的種類、風險 B、附重新產生的方式（不符：$($ruleBad -join ', ')）"
    $newKinds = @($ruleCases | Where-Object { $it = $rpBy[$_.Path.ToLowerInvariant()]; $it -and $it.Kind -eq 'project-artifact' } | ForEach-Object { $_.Kind } | Select-Object -Unique)
    $needKinds = @('.NET', 'Maven', 'Unity', 'Flutter', 'Dart/Flutter', 'SvelteKit', 'Angular', 'Parcel', 'Zig', 'Elixir', 'Haskell', 'PHP')
    Assert (@($needKinds | Where-Object { $newKinds -notcontains $_ }).Count -eq 0) "原本只有 scan-git-projects 認得的種類現在都會列出（$($newKinds -join ', ')）"
    $noMkListed = @('bin', 'obj', 'vendor', 'Library', 'build' | Where-Object { $rpBy.ContainsKey((Join-Path $noMk $_).ToLowerInvariant()) })
    Assert ($noMkListed.Count -eq 0 -and $rpBy.ContainsKey((Join-Path $noMk 'build\web\node_modules').ToLowerInvariant())) "旁邊沒有專案檔的同名資料夾不列，裡面真正的產物仍會找到（誤列：$($noMkListed -join ', ')）"
    $rv = $rpBy[(Join-Path $realVenv '.venv').ToLowerInvariant()]
    Assert ($rv -and $rv.Kind -eq 'python-venv') "有 pyvenv.cfg 的 .venv 維持 python-venv（$($rv.Kind)）"
    # 共用規則的產物不在 git 專案裡時（例如已安裝程式內附的 vendor）：CheckBefore 與文字輸出那一列都提醒可能是已安裝程式的一部分；
    # 在 git 專案裡的、其他種類的產物（node_modules）不加。判斷規則不變，只多一句提醒
    $nrRoot = Join-Path $dev 'notinrepo'
    New-Item -ItemType Directory -Path (Join-Path $nrRoot 'app\vendor'), (Join-Path $nrRoot 'repo\.git'), (Join-Path $nrRoot 'repo\vendor'), (Join-Path $nrRoot 'web\node_modules') -Force | Out-Null
    foreach ($f in 'app\composer.json', 'app\vendor\a.php', 'repo\composer.json', 'repo\vendor\a.php', 'web\package.json', 'web\node_modules\i.js') { 'x' | Set-Content (Join-Path $nrRoot $f) }
    foreach ($nl in @(@('zh-TW', '不在 git 專案裡，可能是已安裝程式的一部分（刪掉該程式可能會壞）'), @('en', 'not in a git repository; may be part of an installed program (deleting it may break that program)'))) {
        $nrSession = Join-Path $work "dev-session-notinrepo-$($nl[0])"
        $nrOut = Run 'scan-dev-artifacts.ps1' @('-SessionDir', $nrSession, '-Roots', $nrRoot, '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches', '-Lang', $nl[0])
        $nrBy = @{}; foreach ($i in @((Read-PccJson (Join-Path $nrSession 'dev-artifacts.json')).items)) { $nrBy[$i.Path.Substring($nrRoot.Length + 1)] = $i }
        $nrApp = $nrBy['app\vendor']; $nrRepo = $nrBy['repo\vendor']; $nrWeb = $nrBy['web\node_modules']; $nrMark = [regex]::Escape($nl[1])
        Assert ($nrApp -and $nrApp.Kind -eq 'project-artifact' -and -not $nrApp.InGitRepo -and $nrApp.Risk -eq 'B' -and @($nrApp.CheckBefore).Count -ge 2 -and "$(@($nrApp.CheckBefore)[0])" -match $nrMark) "不在 git 專案裡的共用規則產物，CheckBefore 第一項提醒可能是已安裝程式的一部分（$($nl[0])：$(@($nrApp.CheckBefore)[0])）"
        Assert ($nrRepo -and $nrRepo.Kind -eq 'project-artifact' -and $nrRepo.InGitRepo -and (@($nrRepo.CheckBefore) -join ' ') -notmatch $nrMark -and $nrWeb -and $nrWeb.Kind -ne 'project-artifact' -and -not $nrWeb.InGitRepo -and (@($nrWeb.CheckBefore) -join ' ') -notmatch $nrMark) "在 git 專案裡的共用規則產物、其他種類的產物不加這句提醒（$($nl[0])：$($nrRepo.Kind)、$($nrWeb.Kind)）"
        $nrRows = @($nrOut -split "`r?`n" | Where-Object { $_ -match $nrMark })
        Assert ($nrRows.Count -eq 1 -and $nrRows[0].Contains((Join-Path $nrRoot 'app\vendor'))) "文字輸出只有不在 git 專案裡的那一列加上提醒（$($nl[0])：$($nrRows.Count) 列）"
    }
    # 共用規則認得的產物在 git 專案裡時，兩支掃描給的路徑相同，報告依路徑合併、只顯示一次
    $dupRoot = Join-Path $dev 'dup'
    New-Item -ItemType Directory -Path (Join-Path $dupRoot 'dotnet\.git'), (Join-Path $dupRoot 'dotnet\bin'), (Join-Path $dupRoot 'dotnet\obj'), (Join-Path $dupRoot 'unity\.git'), (Join-Path $dupRoot 'unity\ProjectSettings'), (Join-Path $dupRoot 'unity\Library') -Force | Out-Null
    'x' | Set-Content (Join-Path $dupRoot 'dotnet\app.csproj'); 'x' | Set-Content (Join-Path $dupRoot 'dotnet\bin\a.dll'); 'x' | Set-Content (Join-Path $dupRoot 'dotnet\obj\b.bin'); 'x' | Set-Content (Join-Path $dupRoot 'unity\Library\c.bin')
    $dupSession = Join-Path $work 'dup-session'
    Run 'scan-git-projects.ps1' @('-SessionDir', $dupSession, '-Roots', $dupRoot, '-MinArtifactMB', '0') | Out-Null
    Run 'scan-dev-artifacts.ps1' @('-SessionDir', $dupSession, '-Roots', $dupRoot, '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches') | Out-Null
    Run 'build-report.ps1' @('-SessionDir', $dupSession) | Out-Null
    $gpD = Read-PccJson (Join-Path $dupSession 'git-projects.json'); $daD = Read-PccJson (Join-Path $dupSession 'dev-artifacts.json')
    $gpPaths = @($gpD.projects | ForEach-Object { $_.Artifacts } | Where-Object { $_ } | ForEach-Object { $_.Path.ToLowerInvariant() } | Sort-Object)
    $daPaths = @($daD.gitRepoArtifacts.items | Where-Object { $_ } | ForEach-Object { $_.Path.ToLowerInvariant() } | Sort-Object)
    Assert ($gpPaths.Count -eq 3 -and ($gpPaths -join '|') -eq ($daPaths -join '|')) "git 專案裡的 .NET、Unity 產物兩支掃描都列出，路徑一致（git：$($gpPaths.Count) 項，開發產物：$($daPaths.Count) 項）"
    $dh = [IO.File]::ReadAllText((Join-Path $dupSession 'report.html'), [Text.Encoding]::UTF8)
    $dupOnce = @($daD.gitRepoArtifacts.items | Where-Object { $_ -and [regex]::Matches($dh, [regex]::Escape($_.Path)).Count -eq 1 })
    Assert ($dupOnce.Count -eq 3 -and $dh -match '兩支掃描都找到') "兩支掃描都找到的共用規則產物在報告中各只顯示一次（$($dupOnce.Count) / 3）"
    # -Roots 指到不存在的資料夾：記在 skippedPaths（Code = missing）並在輸出註明，不是默默略過
    $missSession = Join-Path $work 'dev-session-missing'
    $missOut = Run 'scan-dev-artifacts.ps1' @('-SessionDir', $missSession, '-Roots', (Join-Path $dev 'no-such-folder'), '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', (Join-Path $dev 'none'), '-SkipAppCaches')
    $mSk = @((Read-PccJson (Join-Path $missSession 'dev-artifacts.json')).skippedPaths)
    Assert ($mSk.Count -eq 1 -and $mSk[0].Param -eq '-Roots' -and $mSk[0].Code -eq 'missing' -and $missOut -match '找不到這個資料夾') "-Roots 指到不存在的資料夾時記在 skippedPaths 並註明（$(@($mSk | ForEach-Object { "$($_.Param) $($_.Code)" }) -join ', ')）"
    Assert (@($daUnc.skippedPaths | Where-Object { $_.Code -ne 'not-local' }).Count -eq 0) '不在本機固定磁碟上的位置，skippedPaths 的 Code 是 not-local'
    # 文字輸出預算：很多長路徑的項目時，中英文都不超過約 5000 字，並提示其餘的在 JSON
    $budgetRoot = Join-Path $dev 'budget'; $budgetCodex = Join-Path $dev 'budget-codex'; $longName = 'a-very-long-project-folder-name-for-output-budget-testing-' * 2
    foreach ($bi in 1..14) {
        $bp = Join-Path $budgetRoot "$longName$bi"; New-Item -ItemType Directory -Path (Join-Path $bp 'node_modules') -Force | Out-Null; '{}' | Set-Content (Join-Path $bp 'package.json'); 'x' | Set-Content (Join-Path $bp 'node_modules\i.js')
        $bt = Join-Path $budgetCodex "2026-01-01\$longName$bi"; New-Item -ItemType Directory -Path (Join-Path $bt '.git') -Force | Out-Null
    }
    foreach ($bl in 'zh-TW', 'en') {
        $bOut = Run 'scan-dev-artifacts.ps1' @('-SessionDir', (Join-Path $work "dev-session-budget-$bl"), '-Roots', $budgetRoot, '-MinItemMB', '0', '-ClaudeTempDir', (Join-Path $dev 'none'), '-CodexDirs', $budgetCodex, '-SkipAppCaches', '-Lang', $bl)
        Assert ($bOut.Length -le 5000 -and $bOut -match 'dev-artifacts\.json' -and $bOut -match '(未顯示|not shown)') "長路徑很多時文字輸出仍在預算內（$bl：$($bOut.Length) 字）"
    }
    Write-Host '== health-check：效能設定 =='
    $hcSession = Join-Path $work 'hc-session'
    Run 'health-check.ps1' @('-SessionDir', $hcSession, '-CpuSamples', '1', '-EventDays', '1') | Out-Null
    $hc = Read-PccJson (Join-Path $hcSession 'health.json')
    $ids = @($hc.performanceSettings | ForEach-Object { $_.Id })
    Assert ((@('power-plan', 'storage-sense', 'third-party-services', 'ssd-trim', 'optimize-schedule', 'background-apps') | Where-Object { $ids -notcontains $_ }).Count -eq 0) "效能設定六項都有（$($ids -join ', ')）"
    Assert (@($hc.performanceSettings | Where-Object { -not $_.Advice -or $_.Status -notin 'ok', 'notice', 'unknown' }).Count -eq 0) '每一項都有白話建議與狀態'
    Assert (@($hc.findings | Where-Object { $_.Severity -notin 'critical', 'warn', 'info' }).Count -eq 0) 'findings 嚴重度合法'
    # 沒有 30 分鐘內的 memory.json 時 health-check 會補跑 scan-memory：已認可記憶體的比例改用它量的，兩邊的結論才不會在 90% 邊界互相矛盾
    $hcMem = Read-PccJson (Join-Path $hcSession 'memory.json')
    Assert ($hcMem -and $null -ne $hcMem.system.commitPercent -and [double]$hc.memory.commitPercent -eq [double]$hcMem.system.commitPercent) "health-check 補跑記憶體分析時，已認可記憶體的比例和 memory.json 相同（health $($hc.memory.commitPercent)、memory $($hcMem.system.commitPercent)）"

    Write-Host '== scan-memory：洩漏與孤兒偵測（只結束測試自己建立的程序） =='
    $memCode = @(Get-Content -LiteralPath (Join-Path $scripts 'scan-memory.ps1') -Encoding UTF8 | Where-Object { $_ -notmatch '^\s*#' } | ForEach-Object { $_ -replace "'[^']*'", "''" -replace '"[^"]*"', '""' })
    $memHits = @($memCode | Where-Object { $_ -match $danger -or $_ -match '\.Kill\(|Stop-Process|taskkill|Set-Content|Out-File|Add-Content' })
    Assert ($memHits.Count -eq 0) "scan-memory.ps1 沒有結束程序、刪除或寫檔的指令（$($memHits -join ' | ')）"
    $marker = 'pcc-mem-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    # 以 Handle 持續增加模擬洩漏：不吃記憶體（測試機可能已經很吃緊），而且在掃描前置作業花多久都會一直成長（上限約 5 分鐘）。
    # 每秒約 500 個；取樣 6 秒、門檻 300 個，電腦滿載、只跑到理想速度的一成時仍超過門檻
    $leakCmd = "`$l = New-Object System.Collections.ArrayList; for (`$i = 0; `$i -lt 3000; `$i++) { for (`$j = 0; `$j -lt 50; `$j++) { [void]`$l.Add([System.Threading.ManualResetEvent]::new(`$false)) }; Start-Sleep -Milliseconds 100 } # $marker-leak"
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

    Write-Host '== scan-memory：個資與機密的遮蔽、注意事項的判斷順序（只測函式，不執行整支腳本） =='
    $smAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'scan-memory.ps1'), [ref]$null, [ref]$null)
    $smFns = 'Get-PccHideRules', 'Hide-PccUser', 'Protect-PccCmd', 'Get-PccAppCaution', 'Get-PccAppAdvice'
    foreach ($fn in $smAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $smFns -contains $n.Name }, $false)) { . ([scriptblock]::Create($fn.Extent.Text)) }
    $smVars = '$agentPattern', '$devToolNames', '$devPattern', '$inUseNote', '$serviceNote', '$wslNote', '$vmNote'
    foreach ($as in $smAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $smVars -contains $n.Left.Extent.Text }, $false)) { . ([scriptblock]::Create($as.Extent.Text)) }
    # 假的使用者與電腦名稱；用字串代入，不讀這台電腦的名稱
    $script:PccHideRules = Get-PccHideRules -UserProfiles @('C:\Users\alice', 'C:\Users\ALICE~1') -UserNames @('alice') -ComputerNames @('DESKTOP-PCC1234', 'desktop-pcc1234-long-dns-name')
    $hideCases = @(
        @('C%3A%5CUsers%5Calice%5Cproj', 'alice', 'URL 編碼的使用者資料夾'),
        @('wsl.exe --cd /home/alice/proj', 'alice', 'WSL 的 /home/名稱'),
        @('\\wsl.localhost\Ubuntu\home\alice\proj', 'alice', '\\wsl.localhost 底下的 home'),
        @('D:\alice\proj\run.exe --user alice', 'alice', '不在 Users 底下的使用者名稱'),
        @('C:\Users\Mary Jones\AppData\Local\x.exe', 'Jones', '名稱含空白的其他使用者（路徑）'),
        @('"C:\Users\Mary Jones" --flag', 'Jones', '名稱含空白的其他使用者（引號內）'),
        @('ping desktop-pcc1234-long-dns-name', 'pcc1234', '比 NetBIOS 名稱長的 DNS 主機名稱'),
        @('\\DESKTOP-PCC1234\share', 'PCC1234', '電腦名稱'),
        @('C:/Users/alice/proj /c/Users/alice/x C:\Users\ALICE~1\y', 'alice', '使用者資料夾的各種寫法'))
    foreach ($c in $hideCases) { $h = Hide-PccUser $c[0]; Assert ($h -notmatch [regex]::Escape($c[1]) -and $h -ne $c[0]) "遮蔽 $($c[2])（$h）" }
    Assert ((Hide-PccUser '"C:\Users\Mary Jones" --flag') -match '--flag' -and (Hide-PccUser 'C:\Users\bob\a.exe --keep this') -match '--keep this') '遮蔽其他使用者的名稱時不會把後面的參數一起吃掉'
    # 遮蔽後的文字不能再洩漏：.wslconfig 讀取失敗的例外訊息會帶完整路徑
    Assert ((Hide-PccUser "Access to the path 'C:\Users\alice\.wslconfig' is denied.") -eq "Access to the path '%USERPROFILE%\.wslconfig' is denied.") '例外訊息裡的使用者資料夾換成 %USERPROFILE%'
    Assert ("$(($smAst.Extent.Text -split "`n") -match 'wslCfg\.error\s*=')" -match 'Hide-PccUser') 'wslconfig.error 經過 Hide-PccUser 才寫入'
    # 通用的帳號名稱與太短的名稱不是個資：不遮，才不會把 --user-data-dir 之類的參數弄亂
    $script:PccHideRules = Get-PccHideRules -UserProfiles @('C:\Users\user') -UserNames @('user', 'ab') -ComputerNames @()
    Assert ((Hide-PccUser 'chrome.exe --user-data-dir=D:\data ab.exe') -eq 'chrome.exe --user-data-dir=D:\data ab.exe' -and (Hide-PccUser 'C:\Users\user\proj') -eq '%USERPROFILE%\proj') '通用的帳號名稱（user）與太短的名稱不遮，使用者資料夾仍換成 %USERPROFILE%'
    $script:PccHideRules = Get-PccHideRules -UserProfiles @('C:\Users\alice') -UserNames @('alice') -ComputerNames @('DESKTOP-PCC1234')
    # 機密：值一定要被換掉
    $maskCases = @(
        @('tool --secret-key=xyz123secret', 'xyz123secret'), @('git clone https://ghp_abc123tok@github.com/o/r.git', 'ghp_abc123tok'), @('mysql -u root -p hunter2pw', 'hunter2pw'),
        @('curl -H "Authorization: Bearer abc.def.ghi" https://x', 'abc.def.ghi'), @('curl -H "Authorization: Basic dXNlcjpwYXNz"', 'dXNlcjpwYXNz'), @('tool --api-key "k v secret"', 'k v secret'),
        @('MY_TOKEN=tokval123 node x.js', 'tokval123'), @('tool --no-auth --token tokval456', 'tokval456'), @('tool auth token tokval789', 'tokval789'),
        @('tool --password 12345', '12345'), @('tool --token 123456', '123456'), @('curl https://bob:pw9secret@host/x', 'pw9secret'), @('tool --token=abc --password "p w"', 'p w'))
    foreach ($c in $maskCases) { $m = Protect-PccCmd $c[0]; Assert ($m -notmatch [regex]::Escape($c[1]) -and $m -match '\*\*\*') "遮蔽機密：$($c[0] -replace [regex]::Escape($c[1]), '…')（$m）" }
    # 明顯不是機密的不遮：否定旗標後面的參數、數量、子指令、連接埠
    $keepCases = 'node --no-auth server.js', 'llm --tokens 5', 'llm --max-tokens=4096 --max_tokens 100', 'git credential fill', 'gh auth login', 'docker run -p 8080:80 -p 8080 img', 'chrome.exe --user-data-dir=D:\data', 'node --disable-auth app.js --port 3000'
    foreach ($k in $keepCases) { $m = Protect-PccCmd $k; Assert ($m -eq $k) "不是機密的參數保持原樣：$k（$m）" }
    # 後續補上的形式。已知格式的 token 在執行時才組出來，repo 裡不放長得像真 token 的字串
    $tkGhp = 'ghp_' + ('a1B2' * 9); $tkGho = 'gho_' + ('c3D4' * 9); $tkPat = 'github_pat_' + ('a1B2_' * 8); $tkSk = 'sk-' + ('proj-Ab12' * 3); $tkXox = 'xoxb-' + ('1234-abcd-' * 3)
    $maskCases2 = @(
        # -u／--user 帳號:密碼
        @('curl -u bob:hunter2pw https://x', 'hunter2pw'), @('curl --user bob:hunter2pw https://x', 'hunter2pw'), @('curl -u "bob:hunter 2pw" https://x', 'hunter 2pw'), @('curl --user=bob:hunter2pw x', 'hunter2pw'),
        @('curl --proxy-user bob:hunter2pw x', 'hunter2pw'), @('curl -ubob:hunter2pw https://x', 'hunter2pw'),
        # 連寫的 -p密碼、-hp密碼（限定程式）；sqlcmd 的 -P
        @('mysql -uroot -phunter2pw db', 'hunter2pw'), @('"C:\Program Files\MySQL\bin\mysqldump.exe" -uroot -p12345678 db', '12345678'), @('mariadb -u root -phunter2pw', 'hunter2pw'), @('mysqlsh -uroot -phunter2pw', 'hunter2pw'),
        @('7z a -phunter2pw a.7z x', 'hunter2pw'), @('C:\tools\7za.exe x -p"hunter 2pw" a.7z', 'hunter 2pw'), @('rar a -hphunter2pw a.rar x', 'hunter2pw'), @('unrar x -phunter2pw a.rar', 'hunter2pw'),
        @('"C:\Program Files\WinRAR\WinRAR.exe" a -hphunter2pw a.rar x', 'hunter2pw'), @('sqlcmd -S srv -U sa -P hunter2pw', 'hunter2pw'), @('sqlcmd -S srv -U sa -Phunter2pw -Q x', 'hunter2pw'), @('bcp t out f -U sa -P "hunter 2pw"', 'hunter 2pw'),
        # 關鍵字前直接接英數字的複合字
        @('PGPASSWORD=hunter2pw psql -h x', 'hunter2pw'), @('MYSQL_PWD=hunter2pw mysql', 'hunter2pw'), @('ngrok --authtoken tok12345 http 80', 'tok12345'), @('tool --accesstoken tok12345', 'tok12345'),
        @('tool --apitoken=tok12345', 'tok12345'), @('tool --dbpassword hunter2pw', 'hunter2pw'),
        # pass、passphrase、pw、pat、cookie；redis-cli -a
        @('tool --pass hunter2pw', 'hunter2pw'), @('tool --pass 12345', '12345'), @('tool pass=hunter2pw', 'hunter2pw'), @('DB_PASS=hunter2pw node x', 'hunter2pw'), @('tool --passphrase "my phrase"', 'my phrase'),
        @('keytool -storepass hunter2pw -keypass hunter3pw', 'hunter2pw'), @('keytool -storepass hunter2pw -keypass hunter3pw', 'hunter3pw'), @('plink -pw hunter2pw host', 'hunter2pw'), @('tool --pw=hunter2pw', 'hunter2pw'),
        @('GH_PAT=patval123 node x', 'patval123'), @('tool --pat patval123', 'patval123'), @('curl --cookie "session=abc123xyz" https://x', 'abc123xyz'),
        @('redis-cli -h host -a hunter2pw ping', 'hunter2pw'), @('C:\redis\redis-cli.exe -a "hunter 2pw"', 'hunter 2pw'),
        # 連線字串與標頭
        @('tool --conn "DefaultEndpointsProtocol=https;AccountName=acc;AccountKey=abcDEF123==;EndpointSuffix=core.windows.net"', 'abcDEF123=='), @('tool Endpoint=sb://x.servicebus.windows.net/;SharedAccessKeyName=n;SharedAccessKey=abcDEF123=', 'abcDEF123='),
        @('azcopy copy "https://acc.blob.core.windows.net/c?sv=2022-11-02&sig=abcDEF123%3D&se=2026" x', 'abcDEF123%3D'), @('curl -H "Cookie: session=abc123xyz; other=val456" https://x', 'abc123xyz'),
        @('curl -H "Cookie: session=abc123xyz; other=val456" https://x', 'val456'), @('curl -H Cookie:session=abc123xyz https://x', 'abc123xyz'),
        # 已知格式的裸 token
        @("tool $tkGhp arg", $tkGhp), @("tool $tkGho", $tkGho), @("git clone https://x/$tkPat", $tkPat), @("tool --flag $tkSk", $tkSk), @("slack $tkXox", $tkXox))
    foreach ($c in $maskCases2) { $m = Protect-PccCmd $c[0]; Assert ($m -notmatch [regex]::Escape($c[1]) -and $m -match '\*\*\*') "遮蔽機密：$($c[0] -replace [regex]::Escape($c[1]), '…')（$m）" }
    Assert ((Protect-PccCmd 'curl -u bob:hunter2pw https://x') -eq 'curl -u bob:*** https://x' -and (Protect-PccCmd 'mysql -uroot -phunter2pw db') -eq 'mysql -uroot -p*** db' -and (Protect-PccCmd "tool $tkGhp arg") -eq 'tool *** arg') '只遮機密的部分：帳號、網址與後面的參數保留'
    # 參數名稱（或帶 pass、cookie 的程式名稱）後面緊接另一個參數時，後面那個參數的值不能露出來：每一條的 SECRETX 都要遮掉。
    # 第一組是這個規則早期版本就會遮的寫法（新關鍵字不能讓它們退步）；第二組是後來才加的
    $chainOld = 'sshpass -p SECRETX ssh h', 'C:\cygwin\bin\sshpass -p SECRETX ssh h', 'gopass --token SECRETX', 'keepass -p SECRETX', 'x --cookie-jar --token SECRETX', 'x --cookie-jar -p SECRETX', 'x --cookie-jar x -p SECRETX',
        'x --pass-through --token SECRETX', 'x --pass --token SECRETX', 'gopass token SECRETX', 'x --cookie-jar password SECRETX', 'x --pass /token SECRETX', 'x --pass= --token SECRETX', 'cookie=token SECRETX', 'gopass --opt=-p SECRETX', 'x --pat --api-key "SECRETX y"',
        # - 開頭的密碼、本身含關鍵字的密碼
        'tool --password -SECRETX', 'tool --password -SECRETX next', 'tool --token --SECRETX', 'tool --password mySECRETX foo', 'tool --secret=-SECRETX', 'mysql -p -SECRETX',
        # 各種寫法
        'tool --token SECRETX', 'tool --token=SECRETX', 'tool --token = SECRETX', 'tool --token: SECRETX', 'tool /password:SECRETX', 'tool -password SECRETX', 'MY_TOKEN=SECRETX node x', '{"token": "SECRETX"}', "tool --pwd 'SECRETX y'", 'tool --passwd SECRETX',
        'tool --client-secret SECRETX', 'tool --secret-key SECRETX', 'tool --apikey SECRETX', 'tool --api_key SECRETX', 'tool --access-key SECRETX', 'tool --private-key SECRETX', 'tool --auth SECRETX', 'tool --credential SECRETX', 'tool --bearer SECRETX', 'tool --tokens SECRETX',
        'tool --token-file SECRETX', 'tool --no-auth --token SECRETX', 'curl -H "Authorization: Bearer SECRETX"', 'curl -H "Authorization: SECRETX"', 'git clone https://u:SECRETX@h/r', 'git clone https://SECRETX@h/r', 'mysql -p SECRETX', 'mysql -p "SECRETX y"'
    $chainNew = 'sshpass -pSECRETX ssh h', 'sshpass -e mysql -uroot -pSECRETX', 'x --cookie-jar -u bob:SECRETX', 'x --cookie-jar --user bob:SECRETX', 'curl -sSu bob:SECRETX https://x', 'curl -fsSLubob:SECRETX https://x', 'curl -su "bob:SECRETX y" https://x',
        '//registry.npmjs.org/:_authToken=SECRETX', 'npm config set _password=SECRETX', 'npm --_password=SECRETX', 'npm config set _auth=SECRETX',
        'curl --token Cookie: a=b; c=SECRETX', 'x --cookie-jar -P SECRETX sqlcmd', 'x --cookie-jar -a SECRETX redis-cli'
    foreach ($g in @(@($chainOld, '原本就會遮的寫法仍然會遮'), @($chainNew, '後來補上的寫法'))) {
        $chainBad = @($g[0] | ForEach-Object { $m = Protect-PccCmd $_; if ($m -match 'SECRETX' -or $m -notmatch '\*\*\*') { "$_ → $m" } })
        Assert ($chainBad.Count -eq 0) "$($g[1])：$($g[0].Count) 條都沒有露出機密（露出：$($chainBad -join ' | ')）"
    }
    Assert ((Protect-PccCmd 'sshpass -p SECRETX ssh h') -eq 'sshpass -p *** ssh h' -and (Protect-PccCmd 'gopass --token SECRETX ls') -eq 'gopass *** *** ls' -and (Protect-PccCmd 'tool --password "a token b" --x 1') -eq 'tool --password *** --x 1' -and (Protect-PccCmd 'curl -sSu bob:SECRETX https://x') -eq 'curl -sSu bob:*** https://x') '只遮參數名稱與值，後面的參數保留'
    # 一樣明顯不是機密的不遮：別的程式裡 -p 開頭的一般旗標、沒有密碼的 -u、一般的字（pass、bypass）、編碼的第幾遍、太短的 sk-／ghp_
    $keepCases2 = 'gcc -pthread -pipe -p8080 a.c', 'tool -p8080', 'mysql -u root db', 'mysql -P3306 -h host db', 'docker run -u 1000:1000 img', 'git push -u origin main', 'tool -u https://host:8080/x', 'tool -u C:\dir\x', 'curl -u bob https://x',
        'tool -ufoo:bar', 'git commit -m "first pass at parser"', 'tool --bypass cache', 'compass run x', 'cd C:\dev\pass store', 'tool --passes 3', 'ffmpeg -i a.mp4 -pass 1 -af "highpass=f=200, lowpass=f=3000" out.mp4', 'x264 --pass 2 in.y4m',
        'pwsh -NoProfile -File x.ps1', 'tool --path C:\x --pattern abc', 'tool task-0123456789-0123456789-abc', 'tool design=abc', 'python -m pip install passlib', 'git format-patch -1', 'tool sk-short', 'tool ghp_short',
        '7z a a.7z -mx9 path\file', 'rar a -r a.rar path', 'redis-cli -h host ping', 'tool -a value', 'curl -sSu bob https://x', 'curl -sSLo out.txt https://x:8080/a', 'tar -xvu a:b', 'tool --author bob', 'grep -P "a+b" file', 'tool -P 5432'
    foreach ($k in $keepCases2) { $m = Protect-PccCmd $k; Assert ($m -eq $k) "不是機密的參數保持原樣：$k（$m）" }
    # 命令列可以長達三萬多字：重複樣式很多的極端輸入也要很快處理完
    $swMask = [Diagnostics.Stopwatch]::StartNew()
    foreach ($long in ('ab-' * 10000), ('pass-' * 6000), ('sk-' * 10000), ('token_' * 5000), ('pass=' * 1000), ('token ' * 1000)) { [void](Protect-PccCmd $long) }
    $swMask.Stop()
    Assert ($swMask.Elapsed.TotalSeconds -lt 10) "三萬字、重複樣式很多的命令列，遮蔽在 10 秒內做完（$([math]::Round($swMask.Elapsed.TotalSeconds, 2)) 秒）"
    # Windows 服務（Session 0）同時看起來像 agent 或開發工具時，仍要提醒「不要直接結束」
    $S = { param($b) Format-PccSize $b }
    $mkApp = { param($root, $svc, $agent, $devSrv) [pscustomobject]@{ RootName = $root; Label = $root; Service = $svc; Agent = $agent; DevServer = $devSrv; Browser = $false; PrivateBytes = 1GB; Kinds = @() } }
    $svcAgent = & $mkApp 'codex-windows-sandbox-service.exe' $true $true $false; $svcDev = & $mkApp 'node.exe' $true $false $true
    $svcOnly = & $mkApp 'MsMpEng.exe' $true $false $false; $agentOnly = & $mkApp 'claude.exe' $false $true $false; $devOnly = & $mkApp 'node.exe' $false $false $true
    Assert ((Get-PccAppCaution $svcAgent) -eq "$serviceNote $inUseNote" -and (Get-PccAppCaution $svcDev) -eq "$serviceNote $inUseNote") '服務同時像 agent／開發工具時，兩條注意都附上（先講不要直接結束）'
    Assert ((Get-PccAppCaution $svcOnly) -eq $serviceNote -and (Get-PccAppCaution $agentOnly) -eq $inUseNote -and (Get-PccAppCaution $devOnly) -eq $inUseNote) '只是服務、只是 agent、只是開發工具時各自的注意不變'
    Assert ((Get-PccAppAdvice $svcAgent) -match '不要直接結束' -and (Get-PccAppAdvice $svcDev) -match '不要直接結束' -and (Get-PccAppAdvice $svcOnly) -match '不要直接結束') '服務的建議一律是不要直接結束（就算名稱像 agent 或開發工具）'
    Assert ((Get-PccAppAdvice $agentOnly) -notmatch 'Windows 服務' -and (Get-PccAppAdvice $devOnly) -notmatch 'Windows 服務') '不是服務的 agent 與開發工具，建議不變'
    # 開發工具的判斷：補上 MSBuild、cl、cmake、ninja、make、devenv、python3.x
    $devYes = 'C:\Program Files\Microsoft Visual Studio\MSBuild\Current\Bin\MSBuild.exe /nodemode:1 /nodeReuse:true', '"C:\tools\cmake.exe" --build .', 'C:\Python312\python3.12.exe app.py', 'ninja -C out', 'C:\VS\Common7\IDE\devenv.exe app.sln', 'cl.exe /c a.c', 'make all', 'python3 -m http.server'
    $devNo = 'C:\Windows\System32\notepad.exe a.txt', 'C:\apps\clock.exe', 'C:\apps\makemkv.exe --gui', 'C:\apps\ninjatrader.exe', 'C:\apps\cmaker.exe'
    $devMiss = @($devYes | Where-Object { $_ -notmatch $devPattern }); $devFalse = @($devNo | Where-Object { $_ -match $devPattern })
    Assert ($devMiss.Count -eq 0 -and $devFalse.Count -eq 0) "開發工具的判斷認得 MSBuild、cl、cmake、ninja、make、devenv、python3.x，名稱相近的程式不誤判（漏掉：$($devMiss -join ' | ')；誤判：$($devFalse -join ' | ')）"

    Write-Host '== 報告呈現新的掃描結果 =='
    $repSession = Join-Path $work 'rep-session'; New-Item -ItemType Directory -Path $repSession | Out-Null
    Save-PccJson ([ordered]@{ items = @([ordered]@{ Id = 'windows-old'; Name = 'Windows.old <b>'; Path = 'C:\Windows.old'; Bytes = 5GB; Status = 'ok'; Measure = 'measured'; Risk = 'C'; Method = '設定 > 系統 > 儲存空間'; Note = ''; AdminSteps = '' },
        [ordered]@{ Id = 'winsxs'; Name = 'WinSxS'; Path = 'C:\Windows\WinSxS'; Bytes = $null; Status = 'needs-admin'; Measure = 'reported'; Risk = 'C'; Method = 'DISM'; Note = ''; AdminSteps = 'Dism.exe /Online /Cleanup-Image /AnalyzeComponentStore' }) }) (Join-Path $repSession 'system-items.json')
    Save-PccJson ([ordered]@{ count = 1; apps = @([ordered]@{ Name = 'Fake Game'; Publisher = 'Fake Co'; Version = '1'; InstallDate = '2024-01-02'; EstimatedBytes = $null; FolderBytes = 3GB; LastUsed = [ordered]@{ date = '2025-05-05'; source = 'UserAssist'; runs = 3 }; SharesFolderWith = @(); InsideFolderOf = 'Launcher' }) }) (Join-Path $repSession 'installed-apps.json')
    Save-PccJson ([ordered]@{ largeFiles = @([ordered]@{ Path = 'C:\pagefile.sys'; Bytes = 8GB; LastWrite = '2026-01-01'; SystemFile = $true }); rootFolders = @([ordered]@{ Parent = 'C:\'; Path = 'C:\Program Files'; LooseFiles = $false; Bytes = 20GB; Files = 10 }); rootTotals = @([ordered]@{ Root = 'C:\'; Bytes = 100GB; UnreadableDirs = 3; Seconds = 12.5 }) }) (Join-Path $repSession 'large-items.json')
    Save-PccJson ([ordered]@{ uptimeHours = 1; findings = @(); performanceSettings = @([ordered]@{ Id = 'storage-sense'; Name = '儲存空間感知'; Value = '未開啟'; Status = 'notice'; Advice = '在設定開啟' }) }) (Join-Path $repSession 'health.json')
    Copy-Item -LiteralPath (Join-Path $devSession 'dev-artifacts.json') -Destination $repSession
    Save-PccJson ([ordered]@{ unusedDays = 90
        caches = @([ordered]@{ Display = 'AppData\Local\FakeChat\Code Cache <i>'; Risk = 'A'; Bytes = 300MB; Method = '關閉程式後清除'; Hint = ''; RunningApps = @('FakeChat') })
        oldVersions = @([ordered]@{ Display = 'AppData\Local\ms-playwright\chromium-1091'; Risk = 'B'; Bytes = 400MB; Method = '有較新的版本'; Hint = 'npx playwright uninstall'; RunningApps = @() })
        largeData = @([ordered]@{ Display = '~\.ollama'; Risk = 'B'; Bytes = 20GB; UnusedShare = 0.5; ContainsListed = $false; Hint = 'ollama rm'; RunningApps = @() }) }) (Join-Path $repSession 'app-data.json')
    Save-PccJson ([ordered]@{ gitRun = $false; scope = [ordered]@{ default = $true; roots = @('D:\src') }; summary = [ordered]@{ projects = 2; bytes = 3GB; artifactBytes = 500MB }
        projects = @(
            [ordered]@{ Name = 'proj'; Path = 'D:\src\proj'; GitKind = 'dir'; GitKindText = '.git 是資料夾（一般專案）'; Bytes = 2GB; LastWrite = (Get-Date '2026-01-02 03:04:05').ToString('yyyy-MM-ddTHH:mm:ssK'); Links = 2; Artifacts = @([ordered]@{ Path = 'D:\src\proj\node_modules'; Kind = 'Node.js'; Bytes = 500MB; Rebuild = 'npm install / pnpm install / yarn' }) },
            [ordered]@{ Name = 'proj-feat'; Path = 'D:\src\proj-feat'; GitKind = 'file'; GitKindText = '.git 是檔案（另外建立的 worktree 或子模組；內容沒有讀）'; Bytes = 1GB; LastWrite = ''; Links = 0; ArtifactsTruncated = $true; Artifacts = @() },
            [ordered]@{ Name = 'repo'; Path = $fakeRepo; GitKind = 'dir'; GitKindText = 'dir'; Bytes = 2MB; LastWrite = ''; Links = 0; Artifacts = @([ordered]@{ Path = (Join-Path $wtOpen 'target'); Kind = 'Rust'; Bytes = 1MB; Rebuild = 'cargo build' }) }) }) (Join-Path $repSession 'git-projects.json')
    Run 'build-report.ps1' @('-SessionDir', $repSession) | Out-Null
    $rh = [IO.File]::ReadAllText((Join-Path $repSession 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rh -match '系統層項目' -and $rh -match 'Windows\.old &lt;b&gt;' -and $rh -match 'AnalyzeComponentStore') '報告列出系統層項目（有跳脫）與管理員步驟'
    Assert ($rh -match 'C:\\Program Files' -and $rh -match '讀不到的資料夾 3 個') '報告列出根目錄資料夾大小與讀不到的資料夾數'
    Assert ($rh -match '系統檔，不能直接刪') '報告標出系統檔'
    Assert ($rh -match 'Fake Game' -and $rh -match '重疊' -and $rh -match 'UserAssist') '報告列出已安裝程式、重疊與最後使用來源'
    Assert ($rh -match '效能設定' -and $rh -match '在設定開啟') '報告列出效能設定與建議'
    Assert ($rh -match '開發產物與 AI 工具工作區' -and $rh -match 'rs-proj' -and $rh -match 'dev-artifacts\.json') '報告列出開發產物與 AI 工作區'
    Assert ($rh -match 'Data Deduplication') '報告註明 Data Dedup 磁碟區的大小會高估'
    $dupHits = [regex]::Matches($rh, [regex]::Escape((Join-Path $wtOpen 'target'))).Count
    Assert ($rh -match '開發產物掃描也找到' -and $rh -match '兩支掃描都找到' -and $dupHits -eq 1) "兩支掃描都找到的產物在報告中只顯示一次並註明（出現 $dupHits 次）"
    # 扣除後的數字：合計、風險 A、使用中都要扣掉重複的那一項
    $dupG = @($da.gitRepoArtifacts.items | Where-Object { $_.Path -eq (Join-Path $wtOpen 'target') })[0]
    $expTotal = Format-PccSize ([int64]$da.totals.bytes - [int64]$dupG.Bytes)
    $expA = Format-PccSize ([int64]$da.totals.byRisk.A - $(if ($dupG.Risk -eq 'A') { [int64]$dupG.Bytes } else { 0 }))
    $expUse = [int]$da.totals.inUseCount - $(if ($dupG.InUse) { 1 } else { 0 })
    Assert ($dupG -and $rh.Contains("合計 $expTotal（") -and $rh.Contains("風險 A $expA、") -and $rh.Contains("看起來正在使用 $expUse 項")) "報告扣除重複後的合計、風險 A 與使用中數字正確（合計 $expTotal、A $expA、使用中 $expUse）"
    # 開發產物超過 25 項時，報告提示其餘未顯示的項目數與大小
    $bSession = Join-Path $work 'dev-session-budget-zh-TW'; $bDa = Read-PccJson (Join-Path $bSession 'dev-artifacts.json')
    Run 'build-report.ps1' @('-SessionDir', $bSession) | Out-Null
    $bh = [IO.File]::ReadAllText((Join-Path $bSession 'report.html'), [Text.Encoding]::UTF8)
    Assert (@($bDa.items).Count -gt 25 -and $bh -match "另有 $(@($bDa.items).Count - 25) 項（[^）]+）未顯示，完整清單見 dev-artifacts\.json") "開發產物超過 25 項時報告提示未顯示的項目（共 $(@($bDa.items).Count) 項）"
    Assert ($rh -match '依通則找到的項目' -and $rh -match 'Code Cache &lt;i&gt;' -and $rh -match 'playwright uninstall' -and $rh -match '使用中：FakeChat') '報告列出依通則找到的項目（有跳脫）、官方做法與使用中的程式'
    Assert ($rh -match '掃描範圍（預設的開發資料夾' -and $rh -match '<code>D:\\src</code>') '報告列出 git 掃描的範圍'
    Assert ($rh -match 'Git 專案（只列資訊）' -and $rh -match 'D:\\src\\proj-feat' -and $rh -match '本工具不對 repo 執行 git，是否已推送請自行確認' -and $rh -match 'proj\\node_modules' -and $rh -match 'npm install' -and $rh -match '2026-01-02' -and $rh -match '2 個連結，未展開' -and $rh -notmatch '可移除') '報告列出 git 專案、大小、產物與最後修改時間，並註明不執行 git'
    Run 'build-report.ps1' @('-SessionDir', $repSession, '-Lang', 'en') | Out-Null
    $rhEn = [IO.File]::ReadAllText((Join-Path $repSession 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rhEn -match 'System items' -and $rhEn -match 'Installed programs' -and $rhEn -match 'Performance settings') '英文報告也有新章節'
    Assert ($rhEn -match 'Items found by general rules' -and $rhEn -match 'Git repositories \(information only\)' -and $rhEn -match 'does not run git') '英文報告也有通則與 git 章節'
    Assert ($rh -match '資料夾太多，產物只找了一部分' -and $rhEn -match 'only some artifacts were found') '報告註明哪些專案的產物沒有找完'
    Assert ($rh -match '來路不明的專案先不要在裡面執行 git' -and $rhEn -match 'unknown origin') '報告建議自己執行 git 時，提醒來路不明的專案'
    # 兩支掃描都找到、而且在程式自管位置的產物：只顯示在 Git 表格，所以風險與「程式自管位置」的提醒要顯示在那裡
    $rep2 = Join-Path $work 'rep2-session'; New-Item -ItemType Directory -Path $rep2 | Out-Null
    Copy-Item -LiteralPath (Join-Path $zoneSession 'dev-artifacts.json') -Destination $rep2
    Save-PccJson ([ordered]@{ gitRun = $false; scope = [ordered]@{ default = $false; roots = @($fakeHome) }; summary = [ordered]@{ projects = 1; bytes = 1MB; artifactBytes = 1MB }
        projects = @([ordered]@{ Name = 'myrepo'; Path = $cxRepo; GitKind = 'file'; GitKindText = 'file'; Bytes = 1MB; LastWrite = ''; Links = 0; Artifacts = @([ordered]@{ Path = $zNm.Path; Kind = 'Node.js'; Bytes = 1MB; Rebuild = 'npm install' }) }) }) (Join-Path $rep2 'git-projects.json')
    Run 'build-report.ps1' @('-SessionDir', $rep2) | Out-Null
    $rh2 = [IO.File]::ReadAllText((Join-Path $rep2 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rh2 -match '<span class="chip c-warn">程式自管位置</span>' -and $rh2 -match '<span class="chip">風險 B</span>' -and $rh2 -match '可能是其他程式或外掛自己的 git clone，刪除後該程式可能要重新安裝' -and [regex]::Matches($rh2, [regex]::Escape($zNm.Path)).Count -eq 1) "兩支掃描都找到的產物在 Git 表格顯示風險與「程式自管位置」的提醒，而且只出現一次（$([regex]::Matches($rh2, [regex]::Escape($zNm.Path)).Count) 次）"
    Run 'build-report.ps1' @('-SessionDir', $rep2, '-Lang', 'en') | Out-Null
    $rh2En = [IO.File]::ReadAllText((Join-Path $rep2 'report.html'), [Text.Encoding]::UTF8)
    Assert ($rh2En -match 'Program-managed location' -and $rh2En -match 'Risk B' -and $rh2En -match 'may need to be reinstalled') '英文報告也顯示風險與 Program-managed location 的提醒'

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
    $enRules = Read-PccJson (Join-Path $repo 'skills\pc-cleanup\assets\organize-rules.en.json')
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
    # 新版 PowerShell 7 對 Export-Csv -NoTypeInformation 會發出過時警告，警告文字跟著系統語言（中文系統上是中文）：輸出不能混進這種警告
    Assert ($enPlanOut -notmatch '[\u4e00-\u9fff]' -and $enPlanOut -notmatch 'NoTypeInformation') '英文計畫輸出沒有中文，也沒有 PowerShell 的過時參數警告'
    $enPlan = @(Import-Csv (Get-ChildItem $enSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName)
    $enBy = @{}; foreach ($p in $enPlan) { $enBy[(Split-Path $p.Source -Leaf)] = $p }
    Assert ($enBy['HW1_answer.pdf'].Dest -like '*\Documents\Coursework\*') '作業分到 Documents\Coursework'
    Assert ($enBy['random-file.pdf'].Dest -like '*\Documents\Unsorted\*') '無法判斷的文件分到 Documents\Unsorted'
    Assert ($enBy['photo.png'].Dest -like '*\Images\*') '圖片分到 Images'
    Assert ($enBy['openai-recovery-codes.txt'].Dest -like '*\Personal IDs and Secrets\*') '敏感檔集中到 Personal IDs and Secrets'
    Assert ($enBy['proj'].Dest -like '*\Folders\proj') '子資料夾集中到 Folders'
    $enApplyOut = Run 'organize-apply.ps1' @('-SessionDir', $enSession, '-Plan', (Get-ChildItem $enSession -Filter 'organize-plan-*.csv' | Select-Object -First 1).FullName, '-QuarantineDir', (Join-Path $work 'q-en'), '-Apply', '-Lang', 'en')
    Assert ($enApplyOut -notmatch '[\u4e00-\u9fff]' -and $enApplyOut -notmatch 'NoTypeInformation') '英文執行輸出沒有中文，也沒有 PowerShell 的過時參數警告'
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
