# 唯讀：找出電腦上的 git 專案與 worktree，用 git 判斷有沒有推送、合併，是否需要保留。
# 預設不連網，判斷依上次 fetch 的資料（主資料夾因此一律保留）。加 -Fetch 才會對每個遠端執行 git fetch
# （不帶 --prune、不改動任何分支、不觸發自動 gc／maintenance），讓判斷依據最新的遠端狀態；fetch 會更新 .git 裡的遠端追蹤分支。
# fetch 不會跳出帳密視窗或等待輸入，失敗或逾時就改用上次 fetch 的資料並在結果中標示。
# repo 自己設定裡會執行指令的項目（core.fsmonitor、filter、hook、認證程式、ssh 指令等）不會執行，見 common.ps1 的 Get-PccGitGuard。
# 本腳本只讀取與量測，不刪除任何東西。清理專案產物用 clean-project-artifacts.ps1，移除 worktree 用 remove-worktree.ps1，兩者都要確認後才會動作。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 要找專案的位置；預設是使用者資料夾，以及每顆本機固定磁碟的根目錄（略過 Windows、Program Files、ProgramData、Users）
    [string[]]$Roots,
    [int]$MaxDepth = 8,
    [switch]$Fetch,
    [int]$FetchTimeoutSeconds = 60,
    # 最後一次提交與檔案修改都在這幾天內，就視為「最近還在用」而建議保留
    [int]$RecentDays = 30,
    # 專案產物小於這個大小就不列出
    [int]$MinArtifactMB = 10,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$t0 = Get-Date

$gitCmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $gitCmd) {
    $result = [ordered]@{ collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK'); gitFound = $false; repos = @(); roots = @()
        note = (Msg '找不到 git，無法判斷專案的推送與合併狀態。' 'git was not found, so push and merge status cannot be checked.') }
    Save-PccJson $result (Join-Path $SessionDir 'git-projects.json')
    $result.note
    $global:LASTEXITCODE = 0
    return
}
$gitVersion = ((Invoke-PccGit -Repo $env:SystemRoot -Arguments @('--version') -TimeoutSeconds 15).Out -replace '^git version\s*', '')

# ---- 要掃描的位置 ----
$skipNames = @('.git', 'node_modules', 'AppData', '$Recycle.Bin', 'System Volume Information', '.cache', '.cargo', '.rustup', '.nuget',
    '.gradle', '.m2', '.npm', '.pnpm-store', '.conda', 'anaconda3', 'miniconda3', 'scoop', '.nvm', '.pyenv', '.vscode', '.cursor',
    'target', '.venv', 'venv', '__pycache__', '.tox', 'site-packages', 'PCCleanup')
$rootSpecs = New-Object System.Collections.Generic.List[object]
if ($Roots) {
    foreach ($r in $Roots) { if (Test-Path -LiteralPath $r) { $rootSpecs.Add(@{ Path = (Resolve-PccRealPath $r); Depth = $MaxDepth; Skip = @() }) } }
} else {
    $rootSpecs.Add(@{ Path = $env:USERPROFILE; Depth = $MaxDepth; Skip = @() })
    foreach ($d in Get-PccDriveSnapshot) {
        $dr = "$($d.Drive)\"
        $skip = @('Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Users', 'Recovery', 'PerfLogs') | ForEach-Object { Join-Path $dr $_ }
        $rootSpecs.Add(@{ Path = $dr; Depth = [math]::Min($MaxDepth, 6); Skip = @($skip + $env:USERPROFILE) })
    }
}

# ---- 找出含 .git 的資料夾 ----
$hits = New-Object System.Collections.Generic.List[string]
$rootInfo = foreach ($rs in $rootSpecs) {
    $f = Find-PccNamedItems -Root $rs.Path -MaxDepth $rs.Depth -Match @('.git') -MatchFiles -SkipNames $skipNames -SkipPaths $rs.Skip
    foreach ($h in $f.Hits) { $hits.Add($h.Parent) }
    [pscustomobject]@{ Path = $rs.Path; Dirs = $f.Dirs; Truncated = $f.Truncated; Errors = $f.Errors }
}
$hitPaths = @($hits | Sort-Object -Unique)

# ---- 文字說明 ----
$reasonText = @{
    'modified'           = (Msg '有尚未提交的修改' 'has uncommitted changes')
    'untracked'          = (Msg '有 git 沒有追蹤的新檔案' 'has untracked files')
    'ignored-local'      = (Msg '有被 .gitignore 排除、只存在本機的檔案（例如 .env、本機設定）' 'has git-ignored files that exist only here (for example .env or local settings)')
    'stash'              = (Msg '有 stash 暫存的修改' 'has stashed changes')
    'unpushed'           = (Msg '有提交還沒推送到任何遠端' 'has commits not pushed to any remote')
    'branches-unpushed'  = (Msg '其他本機分支有提交還沒推送' 'other local branches have commits not pushed')
    'no-remote'          = (Msg '沒有設定遠端，這裡是唯一的一份' 'has no remote, so this is the only copy')
    'fetch-failed'       = (Msg '無法連線到遠端確認，結果依上次 fetch 的資料' 'could not reach the remote to confirm; based on the last fetch')
    'fetch-skipped'      = (Msg '沒有 fetch（未加 -Fetch），結果依上次 fetch 的資料' 'not fetched (no -Fetch); based on the last fetch')
    'links'              = (Msg '資料夾裡有 junction 或符號連結；移除時可能連同連結指向的外部資料一起刪掉' 'contains junctions or symbolic links; removing it could delete the data they point to')
    'linked-worktrees'   = (Msg '還有其他 worktree 依附在這個專案' 'other worktrees depend on this repository')
    'detached-unique'    = (Msg 'HEAD 不在任何分支上，且有其他地方沒有的提交' 'HEAD is detached and has commits that exist nowhere else')
    'locked'             = (Msg 'worktree 被鎖定（git worktree lock）' 'the worktree is locked (git worktree lock)')
    'submodule'          = (Msg '是其他專案的子模組，由上層專案管理' 'is a submodule managed by its parent repository')
    'recent'             = (Msg "最近 $RecentDays 天內還有提交或修改" "has commits or changes in the last $RecentDays days")
    'cloud-files'        = (Msg '有只在雲端的檔案（例如 OneDrive），為避免觸發下載而沒有檢查狀態' 'has cloud-only files (for example OneDrive); status was not checked to avoid downloading them')
    'git-error'          = (Msg 'git 無法讀取這個專案' 'git could not read this repository')
    'dubious-ownership'  = (Msg 'git 認為擁有者不明（dubious ownership），沒有更改安全設定，無法判斷' 'git reports dubious ownership; the safety setting was not changed, so it cannot be checked')
    'nested-repos'       = (Msg '資料夾裡還有其他 git 專案或 worktree' 'contains other git repositories or worktrees')
    'missing'            = (Msg 'worktree 的資料夾已不存在，只剩 git 裡的紀錄' 'the worktree folder no longer exists; only git''s record remains')
}
$recentCut = (Get-Date).AddDays(-$RecentDays)

function Get-RemoteUrlSafe([string]$Url) { $Url -replace '(?<=://)[^/@\s]+@', '' }
function ConvertTo-WinPath([string]$P) { if ($P) { ($P -replace '/', '\').TrimEnd('\') } else { $P } }
function Test-HasLine($r) { $r.Code -eq 0 -and $r.Out }

# ---- 依 repo 分組（主資料夾與 worktree 共用同一個 git 目錄） ----
$groups = [ordered]@{}
$errorRepos = New-Object System.Collections.Generic.List[object]
$allTops = New-Object System.Collections.Generic.List[string]
foreach ($p in $hitPaths) {
    $r = Invoke-PccGit -Repo $p -Arguments @('rev-parse', '--path-format=absolute', '--show-toplevel', '--git-common-dir') -TimeoutSeconds 30
    if ($r.Code -ne 0 -and $r.Err -match 'path-format') {
        # 較舊的 git 沒有 --path-format
        $r = Invoke-PccGit -Repo $p -Arguments @('rev-parse', '--show-toplevel', '--git-common-dir') -TimeoutSeconds 30
    }
    $lines = Get-PccGitLines $r.Out
    if ($r.Code -ne 0 -or $lines.Count -lt 2) {
        $code = if ($r.Err -match 'dubious ownership') { 'dubious-ownership' } else { 'git-error' }
        $errorRepos.Add([pscustomobject]@{ Path = $p; Error = $code; Detail = ($r.Err -split "`n")[0] })
        continue
    }
    # 短檔名（例如 RUNNER~1）與 junction 都還原成實際位置，各處比較路徑時才一致
    $top = Get-PccResolved (ConvertTo-WinPath $lines[0])
    $common = ConvertTo-WinPath $lines[1]
    if (-not [System.IO.Path]::IsPathRooted($common)) { $common = [System.IO.Path]::GetFullPath((Join-Path $top $common)) }
    $common = Get-PccResolved $common
    # 子資料夾裡剛好有 .git 檔案時，toplevel 可能不同；以 toplevel 為準
    $allTops.Add($top)
    $key = $common.ToLowerInvariant()
    if (-not $groups.Contains($key)) { $groups[$key] = @{ Common = $common; Members = New-Object System.Collections.Generic.List[string] } }
    if (-not ($groups[$key].Members -contains $top)) { $groups[$key].Members.Add($top) }
}

$repos = New-Object System.Collections.Generic.List[object]
foreach ($g in $groups.Values) {
    $any = $g.Members[0]
    $isSub = ($g.Common -match '\\\.git\\modules\\')
    # worktree 清單（含不在掃描範圍、或資料夾已不存在的 worktree）
    $wl = Invoke-PccGit -Repo $any -Arguments @('worktree', 'list', '--porcelain') -TimeoutSeconds 30
    $wts = New-Object System.Collections.Generic.List[object]
    $cur = $null
    foreach ($line in ("$($wl.Out)" -split "`r?`n")) {
        if ($line -match '^worktree (.+)$') { $cur = [ordered]@{ Path = (Get-PccResolved (ConvertTo-WinPath $Matches[1])); Head = ''; Branch = ''; Detached = $false; Bare = $false; Locked = $false; Prunable = $false }; $wts.Add($cur); continue }
        if (-not $cur) { continue }
        if ($line -match '^HEAD (\w+)') { $cur.Head = $Matches[1] }
        elseif ($line -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] }
        elseif ($line -eq 'detached') { $cur.Detached = $true }
        elseif ($line -eq 'bare') { $cur.Bare = $true }
        elseif ($line -match '^locked') { $cur.Locked = $true }
        elseif ($line -match '^prunable') { $cur.Prunable = $true }
    }
    if (-not $wts.Count) { foreach ($m in $g.Members) { $wts.Add([ordered]@{ Path = $m; Head = ''; Branch = ''; Detached = $false; Bare = $false; Locked = $false; Prunable = $false }) } }
    $main = @($wts | Where-Object { -not $_.Bare })[0]
    $mainPath = if ($main) { $main.Path } else { $any }
    $runIn = if (Test-Path -LiteralPath $mainPath) { $mainPath } else { $any }

    # ---- 遠端與 fetch ----
    $remoteNames = Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('remote') -TimeoutSeconds 15).Out
    $remotes = New-Object System.Collections.Generic.List[object]
    $excludeArgs = New-Object System.Collections.Generic.List[string]
    $fetchStatus = if (-not $remoteNames.Count) { 'no-remote' } elseif (-not $Fetch) { 'skipped' } else { 'ok' }
    # fetch 會用到 repo 設定裡的認證程式、ssh 指令等：先取得覆寫參數，讀不到就不 fetch
    $netGuard = if ($Fetch -and $remoteNames.Count) { Get-PccGitGuard -Repo $runIn } else { $null }
    foreach ($rn in $remoteNames) {
        $url = (Invoke-PccGit -Repo $runIn -Arguments @('remote', 'get-url', $rn) -TimeoutSeconds 15).Out
        $st = 'skipped'; $err = ''
        if ($Fetch -and -not $netGuard.Ok) { $st = 'failed'; $err = $netGuard.Error; $fetchStatus = 'failed' }
        elseif ($Fetch) {
            # repo 設定裡的 uploadpack 會在本機執行（本機路徑的遠端），改用標準的 git-upload-pack
            $up = if ($netGuard.UploadPackRemotes -contains $rn) { @('--upload-pack=git-upload-pack') } else { @() }
            $f = Invoke-PccGit -Repo $runIn -Config $netGuard.Config -ExtraEnv $netGuard.Env -Arguments (@('fetch', '--quiet', '--no-tags', '--no-recurse-submodules') + $up + @($rn)) -TimeoutSeconds $FetchTimeoutSeconds
            $st = if ($f.TimedOut) { 'timeout' } elseif ($f.Code -eq 0) { 'ok' } else { 'failed' }
            if ($st -ne 'ok') { $err = (($f.Err -split "`n") | Where-Object { $_ } | Select-Object -First 1); $fetchStatus = 'failed' }
            else {
                # 遠端已刪除、但本機還留著的追蹤分支不能當成「已推送」的依據：用 ls-remote 取得遠端現有的分支，排除其他的
                $ls = Invoke-PccGit -Repo $runIn -Config $netGuard.Config -ExtraEnv $netGuard.Env -Arguments (@('ls-remote', '--heads') + $up + @($rn)) -TimeoutSeconds $FetchTimeoutSeconds
                if ($ls.Code -eq 0) {
                    $live = @{}
                    foreach ($l in (Get-PccGitLines $ls.Out)) { if ($l -match 'refs/heads/(.+)$') { $live[$Matches[1]] = $true } }
                    $tracking = Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('for-each-ref', '--format=%(refname)', "refs/remotes/$rn/") -TimeoutSeconds 15).Out
                    foreach ($t in $tracking) {
                        $bn = $t.Substring(("refs/remotes/$rn/").Length)
                        if ($bn -ne 'HEAD' -and -not $live.ContainsKey($bn)) { $excludeArgs.Add("--exclude=$rn/$bn") }
                    }
                } else { $st = 'failed'; $err = (($ls.Err -split "`n") | Where-Object { $_ } | Select-Object -First 1); $fetchStatus = 'failed' }
            }
        }
        $remotes.Add([pscustomobject]@{ Name = $rn; Url = (Get-RemoteUrlSafe $url); Fetch = $st; Error = $err })
    }
    $fh = Join-Path $g.Common 'FETCH_HEAD'
    $lastFetch = if (Test-Path -LiteralPath $fh) { (Get-Item -LiteralPath $fh -Force).LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ssK') } else { '' }
    $notRemote = @('--not') + @($excludeArgs) + @('--remotes')

    # ---- 預設分支 ----
    $default = ''
    $sym = Invoke-PccGit -Repo $runIn -Arguments @('symbolic-ref', '-q', '--short', "refs/remotes/$(if ($remoteNames -contains 'origin') { 'origin' } else { @($remoteNames)[0] })/HEAD") -TimeoutSeconds 15
    if ($remoteNames.Count -and (Test-HasLine $sym)) { $default = $sym.Out.Trim() }
    if (-not $default) {
        $cands = @(); foreach ($rn in $remoteNames) { $cands += "$rn/main"; $cands += "$rn/master" }; $cands += 'main', 'master'
        foreach ($c in $cands) {
            $pre = if ($c -match '/') { 'refs/remotes/' } else { 'refs/heads/' }
            if ((Invoke-PccGit -Repo $runIn -Arguments @('rev-parse', '--verify', '-q', "$pre$c") -TimeoutSeconds 15).Code -eq 0) { $default = $c; break }
        }
    }

    # ---- 分支 ----
    $merged = @{}
    if ($default) { foreach ($b in (Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('branch', '--format=%(refname:short)', '--merged', $default) -TimeoutSeconds 30).Out)) { $merged[$b] = $true } }
    $branches = New-Object System.Collections.Generic.List[object]
    $refs = Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('for-each-ref', '--format=%(refname:short)%09%(upstream:short)%09%(committerdate:iso-strict)', 'refs/heads/') -TimeoutSeconds 30).Out
    foreach ($ref in ($refs | Select-Object -First 300)) {
        $parts = $ref -split "`t"
        $n = (Invoke-PccGit -Repo $runIn -Arguments (@('rev-list', '--count', "refs/heads/$($parts[0])") + $notRemote) -TimeoutSeconds 30)
        $branches.Add([pscustomobject]@{
            Name = $parts[0]; Upstream = $(if ($parts.Count -gt 1) { $parts[1] } else { '' }); LastCommit = $(if ($parts.Count -gt 2) { $parts[2] } else { '' })
            Unpushed = $(if ($n.Code -eq 0) { [int]$n.Out } else { -1 }); Merged = [bool]$merged[$parts[0]]
        })
    }
    $tot = Invoke-PccGit -Repo $runIn -Arguments (@('rev-list', '--count', '--branches') + $notRemote) -TimeoutSeconds 60
    $unpushedTotal = if ($tot.Code -eq 0) { [int]$tot.Out } else { -1 }
    $stashCount = (Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('stash', 'list') -TimeoutSeconds 30).Out).Count

    # ---- 每個 worktree ----
    $wtPaths = @($wts | ForEach-Object { $_.Path })
    $wtOut = New-Object System.Collections.Generic.List[object]
    foreach ($w in $wts) {
        if ($w.Bare) { continue }
        $isMain = ($w.Path -eq $mainPath)
        $exists = Test-Path -LiteralPath $w.Path
        $reasons = New-Object System.Collections.Generic.List[string]
        $info = [ordered]@{
            Path = $w.Path; IsMain = $isMain; Exists = $exists; Branch = $w.Branch; Detached = $w.Detached; Locked = $w.Locked; Prunable = $w.Prunable
            LastCommit = ''; LastWrite = ''; Modified = 0; Untracked = 0; IgnoredLocal = @(); Links = @(); HeadUnpushed = -1; HeadMerged = $false
            Bytes = [int64]0; Artifacts = @(); ArtifactBytes = [int64]0; Verdict = ''; Tier = ''; Reasons = @(); ReasonText = @()
        }
        if (-not $exists) {
            $info.Verdict = 'prune'; $info.Tier = 'A'; $reasons.Add('missing')
        } else {
            # 大小：不重複計算放在這個資料夾裡的其他 worktree 或專案
            $nested = @(@($wtPaths) + @($allTops) | Select-Object -Unique | Where-Object { $_ -ne $w.Path -and (Test-PccUnder $_ $w.Path) })
            # .git 另外量：剛才的 fetch 會更新裡面的檔案，不能拿來判斷「最近有沒有在用」
            $dotGit = Join-Path $w.Path '.git'
            $walk = Invoke-PccWalk -Root $w.Path -Skip (@($nested) + $dotGit) -OlderThan $recentCut
            # 走訪不跟進連結，也不會進入找專案時略過的資料夾（例如 node_modules）：在這裡補查連結與藏在裡面的其他 git 專案
            $innerGit = @($walk.GitMarkers | Where-Object { $_ -ne $dotGit })
            $info.Links = @($walk.LinkSamples | Select-Object -First 5)
            $info.Bytes = [int64]$walk.Bytes
            if (Test-Path -LiteralPath $dotGit -PathType Container) { $info.Bytes += [int64](Invoke-PccWalk -Root $dotGit).Bytes }
            $recentChange = ($walk.Bytes -gt $walk.OldBytes)
            $info.LastWrite = $(if ($recentChange) { Msg "最近 $RecentDays 天內" "within $RecentDays days" } else { Msg "超過 $RecentDays 天" "over $RecentDays days ago" })
            $lc = Invoke-PccGit -Repo $w.Path -Arguments @('log', '-1', '--format=%cI') -TimeoutSeconds 15
            if ($lc.Code -eq 0) { $info.LastCommit = $lc.Out.Trim() }
            $hu = Invoke-PccGit -Repo $w.Path -Arguments (@('rev-list', '--count', 'HEAD') + $notRemote) -TimeoutSeconds 30
            $info.HeadUnpushed = if ($hu.Code -eq 0) { [int]$hu.Out } else { -1 }
            if ($default) { $info.HeadMerged = ((Invoke-PccGit -Repo $w.Path -Arguments @('merge-base', '--is-ancestor', 'HEAD', $default) -TimeoutSeconds 30).Code -eq 0) }

            if ($walk.CloudOnlyFiles -gt 0) { $reasons.Add('cloud-files') }
            else {
                $state = Get-PccWorktreeState -Path $w.Path -Nested $nested
                if (-not $state.Ok) { $reasons.Add('git-error') }
                $info.Modified = $state.Modified; $info.Untracked = $state.Untracked
                $info.IgnoredLocal = @($state.IgnoredLocal | Select-Object -First 20)
                $arts = foreach ($a in $state.ArtifactDirs) {
                    $aw = Invoke-PccWalk -Root $a.Path
                    # 裡面有其他 git 專案（.git）的產物資料夾不能清，也不列出
                    if ($aw.GitMarkers.Count) { continue }
                    [pscustomobject]@{ Path = $a.Path; Kind = $a.Kind; Bytes = [int64]$aw.Bytes }
                }
                $info.Artifacts = @($arts | Where-Object { $_.Bytes -ge ([int64]$MinArtifactMB * 1MB) } | Sort-Object Bytes -Descending)
                $info.ArtifactBytes = [int64]0; foreach ($a in $info.Artifacts) { $info.ArtifactBytes += $a.Bytes }
                if ($info.Modified) { $reasons.Add('modified') }
                if ($info.Untracked) { $reasons.Add('untracked') }
                if ($state.IgnoredLocal.Count) { $reasons.Add('ignored-local') }
            }
            if ($w.Locked) { $reasons.Add('locked') }
            # 刪除這個資料夾會連同裡面的其他專案或 worktree 一起刪掉
            if ($nested.Count -or $innerGit.Count) { $reasons.Add('nested-repos') }
            # git worktree remove 會跟進 junction 刪掉外部的資料，有連結就不判為可移除
            if ($walk.SkippedLinks -gt 0) { $reasons.Add('links') }
            if ($isSub) { $reasons.Add('submodule') }
            if ($isMain) {
                # 刪除主資料夾等於刪掉整個 repo：所有分支、stash 都會一起消失
                if (-not $remoteNames.Count) { $reasons.Add('no-remote') }
                # -1 表示無法判斷，一律當成有未推送的提交
                if ($info.HeadUnpushed -ne 0) { $reasons.Add('unpushed') }
                if ($unpushedTotal -ne 0 -and $info.HeadUnpushed -eq 0) { $reasons.Add('branches-unpushed') }
                if ($stashCount) { $reasons.Add('stash') }
                if (@($wts | Where-Object { -not $_.Bare -and $_.Path -ne $mainPath }).Count) { $reasons.Add('linked-worktrees') }
                if ($remoteNames.Count -and $fetchStatus -eq 'failed') { $reasons.Add('fetch-failed') }
                if ($remoteNames.Count -and $fetchStatus -eq 'skipped') { $reasons.Add('fetch-skipped') }
            } else {
                # 移除 worktree 不會刪除它的分支；只有 HEAD 不在分支上、又沒有其他地方有的提交才會遺失
                if ($w.Detached) {
                    $c = Invoke-PccGit -Repo $w.Path -Arguments @('rev-list', '--count', 'HEAD', '--not', '--branches', '--remotes') -TimeoutSeconds 30
                    if ($c.Code -ne 0 -or [int]$c.Out -gt 0) { $reasons.Add('detached-unique') }
                }
            }
            $lcRecent = $false
            if ($info.LastCommit) { try { $lcRecent = ([datetime]::Parse($info.LastCommit) -gt $recentCut) } catch { } }
            $hard = @($reasons | Where-Object { $_ -ne 'recent' })
            if (-not $hard.Count -and ($lcRecent -or $recentChange)) { $reasons.Add('recent') }
            if ($reasons.Count) {
                $info.Verdict = if ($info.Artifacts.Count) { 'keep-artifacts-ok' } else { 'keep' }
                $info.Tier = if ($info.Artifacts.Count) { 'B' } else { '' }
            } else { $info.Verdict = 'removable'; $info.Tier = 'B' }
        }
        $info.Reasons = @($reasons)
        $info.ReasonText = @($reasons | ForEach-Object { $reasonText[$_] })
        $wtOut.Add([pscustomobject]$info)
    }

    $repos.Add([pscustomobject]@{
        Name = (Split-Path $mainPath -Leaf); MainPath = $mainPath; GitDir = $g.Common; IsSubmodule = $isSub
        Remotes = $remotes.ToArray(); FetchStatus = $fetchStatus; LastFetch = $lastFetch; DefaultBranch = $default
        UnpushedTotal = $unpushedTotal; StashCount = $stashCount; Branches = $branches.ToArray()
        Worktrees = $wtOut.ToArray()
    })
}

foreach ($e in $errorRepos) {
    $repos.Add([pscustomobject]@{
        Name = (Split-Path $e.Path -Leaf); MainPath = $e.Path; GitDir = ''; IsSubmodule = $false; Remotes = @(); FetchStatus = 'error'; LastFetch = ''; DefaultBranch = ''
        UnpushedTotal = -1; StashCount = 0; Branches = @(); Error = $e.Detail
        Worktrees = @([pscustomobject]@{ Path = $e.Path; IsMain = $true; Exists = $true; Verdict = 'keep'; Tier = ''; Reasons = @($e.Error); ReasonText = @($reasonText[$e.Error]); Bytes = [int64]0; Artifacts = @(); ArtifactBytes = [int64]0 })
    })
}

$allWt = @($repos | ForEach-Object { $_.Worktrees })
$sumOf = { param($list, $prop) $s = [int64]0; foreach ($x in $list) { $s += [int64]$x.$prop }; $s }
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    gitFound = $true; gitVersion = $gitVersion
    fetch = [ordered]@{ enabled = [bool]$Fetch; timeoutSeconds = $FetchTimeoutSeconds }
    recentDays = $RecentDays
    roots = @($rootInfo)
    durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    repos = $repos.ToArray()
    summary = [ordered]@{
        repos = $repos.Count; worktrees = $allWt.Count
        keep = @($allWt | Where-Object { $_.Verdict -in 'keep', 'keep-artifacts-ok' }).Count
        removable = @($allWt | Where-Object Verdict -eq 'removable').Count
        removableBytes = (& $sumOf @($allWt | Where-Object Verdict -eq 'removable') 'Bytes')
        prune = @($allWt | Where-Object Verdict -eq 'prune').Count
        artifactBytes = (& $sumOf $allWt 'ArtifactBytes')
    }
    notes = @(
        (Msg '「已推送」表示提交存在於任何一個遠端分支上；遠端已刪除的分支不算。' '"Pushed" means the commits exist on some remote branch; branches already deleted on the remote do not count.'),
        (Msg '移除 worktree 不會刪除分支；刪除主資料夾則會連同所有分支、stash 一起刪除。' 'Removing a worktree keeps its branch; deleting the main folder deletes every branch and stash with it.'),
        (Msg '專案產物（node_modules、target 等）只在名稱、同層的專案檔與 .gitignore 三者都符合時才列出。' 'Project artifacts (node_modules, target and so on) are listed only when the name, the project file next to it and .gitignore all agree.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'git-projects.json')

$verdictLabel = @{ keep = (Msg '保留' 'keep'); 'keep-artifacts-ok' = (Msg '保留（產物可清）' 'keep (artifacts ok)'); removable = (Msg '可移除' 'removable'); prune = (Msg '清除紀錄' 'prune record') }
Msg "找到 $($repos.Count) 個 git 專案、$($allWt.Count) 個資料夾（含 worktree）。" "Found $($repos.Count) git repositories and $($allWt.Count) folders (including worktrees)."
foreach ($r in $repos) {
    $fs = switch ($r.FetchStatus) { 'ok' { Msg '已 fetch' 'fetched' } 'failed' { Msg 'fetch 失敗，用上次資料' 'fetch failed, using last fetch' } 'skipped' { Msg '未 fetch' 'not fetched' } 'no-remote' { Msg '沒有遠端' 'no remote' } default { $r.FetchStatus } }
    "{0}  [{1}]" -f $r.MainPath, $fs
    foreach ($w in $r.Worktrees) {
        $tag = if ($w.IsMain) { Msg '主資料夾' 'main' } else { 'worktree' }
        $line = "  {0,-9} {1,-18} {2,10}  {3}" -f $tag, $verdictLabel[$w.Verdict], (Format-PccSize $w.Bytes), $(if ($w.IsMain) { '' } else { $w.Path })
        $line
        if ($w.ReasonText.Count) { '            ' + ($w.ReasonText -join (Msg '；' '; ')) }
        foreach ($a in $w.Artifacts) { "            {0} {1,10}  {2}" -f (Msg '產物' 'artifact'), (Format-PccSize $a.Bytes), $a.Path }
    }
}
foreach ($ri in $rootInfo) { if ($ri.Truncated) { Msg "注意：$($ri.Path) 的資料夾太多，只掃了一部分。可用 -Roots 指定專案所在位置。" "Note: $($ri.Path) has too many folders and was only partly scanned. Use -Roots to point at where your projects are." } }
$s = $result.summary
Msg "可移除：$($s.removable) 個（$(Format-PccSize $s.removableBytes)）；可清除紀錄：$($s.prune) 個；可清的專案產物：$(Format-PccSize $s.artifactBytes)" "Removable: $($s.removable) ($(Format-PccSize $s.removableBytes)); records to prune: $($s.prune); cleanable project artifacts: $(Format-PccSize $s.artifactBytes)"
$global:LASTEXITCODE = 0
