# 唯讀：列出電腦上的 git 專案與大小，只看檔案系統，完全不執行 git。
# 不執行 git、也不開啟 .git 裡任何檔案的內容（不讀 HEAD、config、FETCH_HEAD、.git 檔等）：只列舉名稱、讀屬性、大小與修改時間，
# 而且不跟進任何 junction／符號連結。原因：專案可能來自別人，repo 裡的設定或指標檔可以讓 git（或讀檔的 PowerShell）
# 經 SMB 連到外部主機（可能送出 NTLM 認證），或執行 repo 裡指定的指令；先檢查再讓 git 讀的做法一直有新的繞過方式。
# 因此本腳本不判斷「有沒有推送、能不能刪」：是否已推送、有沒有未提交的修改，由使用者自己在專案裡用 git 確認。
# 預設只找常見的開發資料夾（見 common.ps1 的 Get-PccGitDefaultRoots），不找下載、桌面、OneDrive、暫存、AppData。
# 本腳本只讀取與量測，不刪除任何東西。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 要找專案的位置；預設只找常見的開發資料夾（使用者資料夾底下的 source、repos、Code、Projects、dev、GitHub、文件\GitHub，
    # 以及每顆本機固定磁碟根目錄的 Code、src、repos、Projects、dev、GitHub）。只接受本機固定磁碟上的位置
    [string[]]$Roots,
    [int]$MaxDepth = 8,
    # 檔案最後修改時間在這幾天內，就標成「最近有修改」
    [int]$RecentDays = 30,
    # 專案產物小於這個大小就不逐一列出（仍計入產物總計）
    [int]$MinArtifactMB = 10,
    # 每個專案找產物時最多列舉幾個資料夾（至少 1）；超過就停止，並在該專案標 ArtifactsTruncated
    [ValidateRange(1L, 9223372036854775807L)][int64]$MaxDirsPerProject = 200000,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$t0 = Get-Date

# ---- 要掃描的位置 ----
$skipNames = @('node_modules', 'AppData', '$Recycle.Bin', 'System Volume Information', '.cache', '.cargo', '.rustup', '.nuget',
    '.gradle', '.m2', '.npm', '.pnpm-store', '.conda', 'anaconda3', 'miniconda3', 'scoop', '.nvm', '.pyenv', '.vscode', '.cursor',
    'target', '.venv', 'venv', '__pycache__', '.tox', 'site-packages', 'PCCleanup') + $script:PccGitScanSkipNames
# 下載、桌面、OneDrive、暫存、AppData：預設範圍與 -Roots 底下都不進入（-Roots 本身直接指到這些位置時除外）
$excludedPaths = @(Get-PccGitScanExcludedPaths)
$rootSpecs = New-Object System.Collections.Generic.List[object]
$scopeSkipped = @()
if ($Roots) {
    foreach ($r in $Roots) {
        # 先只用字串與磁碟代號確認是本機固定磁碟上的路徑（路徑上的連結也不能指到網路或抽取式磁碟），才去開啟它；
        # GetFullPath 要放在檢查之後：路徑含 ~ 時它會查檔案系統展開短檔名，UNC 會在檢查前就連到外部主機
        $ra = ConvertTo-PccArgPath $r
        if (Get-PccUnsafePathReason $ra) { $scopeSkipped += [pscustomobject]@{ Path = $r; Reason = 'not-local' }; continue }
        $rf = try { [System.IO.Path]::GetFullPath($ra) } catch { $ra }
        if (-not (Test-Path -LiteralPath $rf -PathType Container)) { $scopeSkipped += [pscustomobject]@{ Path = $r; Reason = 'missing' }; continue }
        $rp = Get-PccResolved $rf
        $rootSpecs.Add(@{ Path = $rp; Skip = @($excludedPaths | Where-Object { -not (Test-PccUnder $rp $_) }) })
    }
} else {
    $dr = Get-PccGitDefaultRoots -Excluded $excludedPaths
    foreach ($p in $dr.Roots) { $rootSpecs.Add(@{ Path = $p; Skip = $excludedPaths }) }
    $scopeSkipped = @($dr.Skipped)
}

# ---- 找出含 .git 的資料夾（.git 是資料夾、檔案或連結都算；不跟進連結、不讀內容） ----
$found = [ordered]@{}
$rootInfo = foreach ($rs in $rootSpecs) {
    $f = Find-PccNamedItems -Root $rs.Path -MaxDepth $MaxDepth -Match @('.git') -MatchFiles -ReportLinks -SkipNames $skipNames -SkipPaths $rs.Skip
    foreach ($h in $f.Hits) {
        $k = $h.Parent.ToLowerInvariant()
        if ($found.Contains($k)) { continue }
        $kind = if ($h.IsLink) { 'link' } elseif ($h.IsDir) { 'dir' } else { 'file' }
        $found[$k] = [pscustomobject]@{ Path = $h.Parent.TrimEnd('\'); GitKind = $kind }
    }
    [pscustomobject]@{ Path = $rs.Path; Dirs = $f.Dirs; Truncated = $f.Truncated; Errors = $f.Errors }
}
$hitList = @($found.Values | Sort-Object Path)
$allPaths = @($hitList | ForEach-Object Path)

$kindText = @{
    dir  = (Msg '.git 是資料夾（一般專案）' '.git is a folder (a regular repository)')
    file = (Msg '.git 是檔案（另外建立的 worktree 或子模組；內容沒有讀）' '.git is a file (a linked worktree or a submodule; its content was not read)')
    link = (Msg '.git 是連結，未展開' '.git is a link; not followed')
}
$recentCut = (Get-Date).AddDays(-$RecentDays)
$artifactNames = @($script:PccArtifactRules | ForEach-Object { $_.name } | Select-Object -Unique)

# ---- 每個專案：大小、產物、最後修改時間（只用檔案系統的資訊） ----
$projects = New-Object System.Collections.Generic.List[object]
foreach ($h in $hitList) {
    $p = $h.Path
    # 放在這個專案裡的其他專案（例如 .claude\worktrees\<名稱>、子模組）另外列出，不重複計算
    $nested = @($allPaths | Where-Object { $_ -ne $p -and (Test-PccUnder $_ $p) })
    $dotGit = Join-Path $p '.git'
    # 產物：依資料夾名稱與同層的專案檔判斷（不問 git），不進入 .git、其他專案與連結。
    # 名稱相符的資料夾走訪器不會再往下找；它不是產物時（例如不是 Gradle 專案的 build 資料夾）就是一般資料夾，裡面可能還有產物
    # （build\node_modules），所以從它再找一次，深度接著算。node_modules、venv、__pycache__ 與「.」開頭的名稱例外：
    # 旁邊沒有專案檔時也不往裡面找（裡面是套件自己的檔案，會找到一大堆套件裡的 node_modules、__pycache__）。
    # 每個專案列舉的資料夾總數以 $MaxDirsPerProject 為限，沒找完時記在 ArtifactsTruncated
    $arts = New-Object System.Collections.Generic.List[object]
    $artTruncated = $false; $dirsLeft = [int64]$MaxDirsPerProject
    $nestedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $nested) { [void]$nestedSet.Add($n.TrimEnd('\')) }
    $pending = New-Object System.Collections.Generic.Queue[object]
    $pending.Enqueue(@($p, 0))
    while ($pending.Count) {
        $qi = $pending.Dequeue(); $left = $MaxDepth - [int]$qi[1]
        if ($left -lt 1) { continue }
        if ($dirsLeft -lt 1) { $artTruncated = $true; break }
        $cand = Find-PccNamedItems -Root $qi[0] -MaxDepth $left -Match $artifactNames -SkipNames @('.git') -SkipPaths $nested -MaxDirs $dirsLeft
        $dirsLeft -= [int64]$cand.Dirs
        if ($cand.Truncated) { $artTruncated = $true }
        foreach ($c in @($cand.Hits | Where-Object { $_.IsDir -and -not $_.IsLink })) {
            # 名稱剛好是產物名稱的巢狀專案（例如子模組放在 vendor、build 底下）：它另外列成一個專案，
            # 這裡不當成產物、也不往裡面找，否則裡面的產物會同時算進外層專案與它自己
            if ($nestedSet.Contains($c.Path.TrimEnd('\'))) { continue }
            $kind = Get-PccArtifactKind $c.Path
            if (-not $kind) {
                if ($c.Name -notmatch '^(\.|node_modules$|venv$|__pycache__$)') { $pending.Enqueue(@($c.Path, ([int]$qi[1] + $c.Depth))) }
                continue
            }
            $aw = Invoke-PccWalk -Root $c.Path -Skip $nested
            $arts.Add([pscustomobject]@{ Path = $c.Path; Kind = $kind; Bytes = [int64]$aw.Bytes; Rebuild = $script:PccArtifactRebuild[$kind] })
        }
    }
    # 其餘的檔案（不含 .git、產物與其他專案）：大小與最後修改時間
    $walk = Invoke-PccWalk -Root $p -Skip (@($nested) + $dotGit + @($arts | ForEach-Object Path))
    $gitBytes = [int64]0
    if ($h.GitKind -eq 'dir') { $gitBytes = [int64](Invoke-PccWalk -Root $dotGit -Skip $nested).Bytes }
    $artBytes = [int64]0; foreach ($a in $arts) { $artBytes += $a.Bytes }
    $lastWrite = ''; $recent = $false
    if ($walk.NewestFileTime -gt 0) {
        $lw = [datetime]::FromFileTime($walk.NewestFileTime)
        $lastWrite = $lw.ToString('yyyy-MM-ddTHH:mm:ssK'); $recent = ($lw -gt $recentCut)
    }
    $projects.Add([pscustomobject]@{
        Name = (Split-Path $p -Leaf); Path = $p; GitKind = $h.GitKind; GitKindText = $kindText[$h.GitKind]
        Bytes = ([int64]$walk.Bytes + $gitBytes + $artBytes); WorkBytes = [int64]$walk.Bytes; GitBytes = $gitBytes
        ArtifactBytes = $artBytes; Artifacts = @($arts | Where-Object { $_.Bytes -ge ([int64]$MinArtifactMB * 1MB) } | Sort-Object Bytes -Descending)
        LastWrite = $lastWrite; Recent = $recent; Links = [int]$walk.SkippedLinks; CloudOnlyFiles = [int64]$walk.CloudOnlyFiles
        Unreadable = [int]$walk.Errors; Nested = @($nested)
        # 資料夾太多，產物沒有找完（沒找到的產物仍算在 WorkBytes 裡，總大小不受影響）
        ArtifactsTruncated = $artTruncated
    })
}

$sumOf = { param($list, $prop) $s = [int64]0; foreach ($x in $list) { $s += [int64]$x.$prop }; $s }
$noGitNote = Msg '本工具不對 repo 執行 git，也不讀 .git 裡的檔案內容，所以不知道有沒有未提交的修改、有沒有推送。是否已推送、能不能刪，請自己在專案裡用 git 確認（例如 git status、git stash list、git log --branches --not --remotes）。來路不明的專案先不要在裡面執行 git：專案的設定可以讓 git 執行它指定的程式（例如 core.fsmonitor）。' 'This tool does not run git in any repository or read any file inside .git, so it does not know about uncommitted changes or unpushed commits. Check whether a repository is pushed and safe to delete yourself with git in that repository (for example git status, git stash list, git log --branches --not --remotes). Do not run git inside a repository of unknown origin: its settings can make git run a program it names (for example core.fsmonitor).'
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    gitRun = $false
    note = $noGitNote
    recentDays = $RecentDays; minArtifactMB = $MinArtifactMB
    roots = @($rootInfo)
    # 實際找專案的範圍：default 表示用預設的開發資料夾清單；skippedRoots 是沒有掃的位置（在排除清單、不在本機固定磁碟上或不存在）
    scope = [ordered]@{ default = (-not $Roots); roots = @($rootInfo | ForEach-Object Path); skippedRoots = @($scopeSkipped)
        excludedNames = @($script:PccGitScanSkipNames); excludedPaths = @($excludedPaths) }
    durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    projects = $projects.ToArray()
    summary = [ordered]@{
        projects = $projects.Count
        gitFolders = @($projects | Where-Object GitKind -eq 'dir').Count
        gitFiles = @($projects | Where-Object GitKind -eq 'file').Count
        gitLinks = @($projects | Where-Object GitKind -eq 'link').Count
        bytes = (& $sumOf $projects 'WorkBytes') + (& $sumOf $projects 'GitBytes') + (& $sumOf $projects 'ArtifactBytes')
        artifactBytes = (& $sumOf $projects 'ArtifactBytes')
        recent = @($projects | Where-Object Recent).Count
    }
    notes = @(
        $noGitNote,
        (Msg '專案產物（node_modules、target 等）只依資料夾名稱與同層的專案檔判斷，沒有確認是否被 .gitignore 排除；本工具不會刪除它們。' 'Project artifacts (node_modules, target and so on) are identified only by folder name and the project file next to them, without checking .gitignore; this tool never deletes them.'),
        (Msg '最後修改時間是檔案系統記錄的時間（不含 .git 與產物），不是最後一次提交的時間。' 'The last-modified time is the file system time of the files (excluding .git and artifacts), not the time of the last commit.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'git-projects.json')

if ($Roots) { Msg '掃描範圍（-Roots 指定）：' 'Scanned (from -Roots):' } else { Msg '掃描範圍（預設的開發資料夾；下載、桌面、OneDrive、暫存、AppData 不掃，其他位置用 -Roots 指定）：' 'Scanned (default developer folders; Downloads, Desktop, OneDrive, temp and AppData are not scanned; use -Roots for other places):' }
if ($rootInfo) { foreach ($ri in @($rootInfo)) { "  $($ri.Path)" } } elseif ($Roots) { Msg '  （指定的位置都沒有掃描，原因見下方）' '  (none of the given places were scanned; see the reasons below)' } else { Msg '  （沒有找到任何預設的開發資料夾）' '  (none of the default developer folders exist)' }
foreach ($sk in @($scopeSkipped)) { Msg "  略過：$($sk.Path)（$($sk.Reason)）" "  skipped: $($sk.Path) ($($sk.Reason))" }
Msg "找到 $($projects.Count) 個 git 專案（含另外建立的 worktree 與子模組）。" "Found $($projects.Count) git repositories (including linked worktrees and submodules)."
foreach ($pr in $projects) {
    $when = if ($pr.LastWrite) { $pr.LastWrite -replace 'T.*$', '' } else { Msg '沒有檔案' 'no files' }
    "{0,10}  {1}" -f (Format-PccSize $pr.Bytes), $pr.Path
    $extra = @($pr.GitKindText, (Msg "最後修改 $when" "last modified $when"))
    if ($pr.Links) { $extra += (Msg "裡面有 $($pr.Links) 個連結，未展開" "$($pr.Links) links inside, not followed") }
    if ($pr.CloudOnlyFiles) { $extra += (Msg "$($pr.CloudOnlyFiles) 個只在雲端的檔案沒有計入" "$($pr.CloudOnlyFiles) cloud-only files not counted") }
    '            ' + ($extra -join (Msg '；' '; '))
    foreach ($a in $pr.Artifacts) { "            {0} {1,10}  {2}  ({3})" -f (Msg '產物' 'artifact'), (Format-PccSize $a.Bytes), $a.Path, $a.Kind }
    if ($pr.ArtifactsTruncated) { '            ' + (Msg "注意：這個專案的資料夾太多，產物只找了一部分（沒列出的仍算在專案大小裡）。要找完可以用 -MaxDirsPerProject 調高上限（目前 $MaxDirsPerProject）再掃一次。" "Note: this repository has too many folders, so only some artifacts were found (the rest still count toward its size). To find them all, scan again with a higher -MaxDirsPerProject (now $MaxDirsPerProject).") }
}
foreach ($ri in $rootInfo) { if ($ri.Truncated) { Msg "注意：$($ri.Path) 的資料夾太多，只掃了一部分。可用 -Roots 指定專案所在位置。" "Note: $($ri.Path) has too many folders and was only partly scanned. Use -Roots to point at where your projects are." } }
$s = $result.summary
Msg "合計 $(Format-PccSize $s.bytes)，其中專案產物 $(Format-PccSize $s.artifactBytes)；最近 $RecentDays 天內有修改的專案 $($s.recent) 個。" "Total $(Format-PccSize $s.bytes), of which project artifacts $(Format-PccSize $s.artifactBytes); $($s.recent) repositories modified in the last $RecentDays days."
$noGitNote
$global:LASTEXITCODE = 0
