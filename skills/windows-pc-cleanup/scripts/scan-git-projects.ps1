# 唯讀：找出電腦上的 git 專案與 worktree，用 git 判斷有沒有推送、合併，是否需要保留。
# 不 fetch、不使用網路協定：不執行 fetch、ls-remote 或任何遠端相關的程式（認證程式、ssh、remote helper）。
# 執行任何 git 前先由 PowerShell 讀 git 會讀的設定與指標檔（極保守規則，見 common.ps1 的 Get-PccGitNetworkRisk）：
# 指到網路路徑（UNC、網路磁碟機）或有無法確認的寫法（接續行、%(prefix)、連續兩個斜線等）時，不對它執行 git，直接保留（network-path／unverified-paths）。
# 預設只找常見的開發資料夾（見 common.ps1 的 Get-PccGitDefaultRoots），不找下載、桌面、OneDrive、暫存、AppData。
# 「有沒有推送」依本機留著的遠端追蹤分支（上次 fetch 或 push 時的紀錄）判斷，可能不是最新；結果會附上紀錄的時間。
# 需要最新狀態時，由使用者自己在專案裡執行 git fetch 後重新掃描。
# repo 自己設定裡會執行指令的項目（core.fsmonitor、filter、hook 等）不會執行，見 common.ps1 的 Invoke-PccGit 與 Get-PccGitGuard。
# 本腳本只讀取與量測，不刪除任何東西。清理專案產物用 clean-project-artifacts.ps1，移除 worktree 用 remove-worktree.ps1，兩者都要確認後才會動作。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 要找專案的位置；預設只找常見的開發資料夾（使用者資料夾底下的 source、repos、Code、Projects、dev、GitHub、文件\GitHub，
    # 以及每顆本機固定磁碟根目錄的 Code、src、repos、Projects、dev、GitHub）。指定其他位置時，不要指到下載資料夾等放來路不明檔案的地方
    [string[]]$Roots,
    [int]$MaxDepth = 8,
    # 遠端追蹤分支的紀錄超過這幾天，就不拿來判斷主資料夾能不能移除（一律保留）
    [int]$MaxRemoteAgeDays = 30,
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
    'target', '.venv', 'venv', '__pycache__', '.tox', 'site-packages', 'PCCleanup') + $script:PccGitScanSkipNames
# 下載、桌面、OneDrive、暫存、AppData：預設範圍與 -Roots 底下都不進入（-Roots 本身直接指到這些位置時除外）
$excludedPaths = @(Get-PccGitScanExcludedPaths)
$rootSpecs = New-Object System.Collections.Generic.List[object]
$scopeSkipped = @()
if ($Roots) {
    foreach ($r in $Roots) {
        # 先確認是本機固定磁碟上的路徑（白名單），才去開啟它；網路、抽取式磁碟等位置不掃
        $rf = try { [System.IO.Path]::GetFullPath($r) } catch { $r }
        if (Get-PccUnsafePathReason $rf) { $scopeSkipped += [pscustomobject]@{ Path = $r; Reason = 'not-local' }; continue }
        if (-not (Test-Path -LiteralPath $rf)) { $scopeSkipped += [pscustomobject]@{ Path = $r; Reason = 'missing' }; continue }
        $rp = Resolve-PccRealPath $rf
        $rootSpecs.Add(@{ Path = $rp; Depth = $MaxDepth; Skip = @($excludedPaths | Where-Object { -not (Test-PccUnder $rp $_) }) })
    }
} else {
    $dr = Get-PccGitDefaultRoots -Excluded $excludedPaths
    foreach ($p in $dr.Roots) { $rootSpecs.Add(@{ Path = $p; Depth = $MaxDepth; Skip = $excludedPaths }) }
    $scopeSkipped = @($dr.Skipped)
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
    'unpushed'           = (Msg '有提交還沒推送（不在它的 upstream 或任何遠端追蹤分支上）' 'has commits not pushed (not on its upstream or any remote-tracking branch)')
    'branches-unpushed'  = (Msg '其他本機分支有提交還沒推送' 'other local branches have commits not pushed')
    'no-remote'          = (Msg '沒有設定遠端，這裡是唯一的一份' 'has no remote, so this is the only copy')
    'no-upstream'        = (Msg '有分支沒有設定 upstream（追蹤的遠端分支），無法確認是否已推送；推送並設定 upstream（git push -u）後重新掃描' 'some branches have no upstream, so pushing cannot be confirmed; push with an upstream (git push -u), then scan again')
    'upstream-gone'      = (Msg '有分支的 upstream 在本機已不存在（遠端分支可能已刪除，或從沒 fetch 過）；自己執行 git fetch 後重新掃描' 'some branches have an upstream that no longer exists locally (deleted on the remote, or never fetched); run git fetch yourself, then scan again')
    'remote-stale'       = (Msg "遠端追蹤分支的紀錄超過 $MaxRemoteAgeDays 天或時間不明，可能不是最新；自己執行 git fetch 後重新掃描" "the remote-tracking record is older than $MaxRemoteAgeDays days or of unknown age; run git fetch yourself, then scan again")
    'branches-unchecked' = (Msg '分支太多，沒有全部檢查' 'too many branches to check them all')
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
    'unverified-paths'   = (Msg '專案的 git 設定或指標檔有無法確認安全的寫法（例如接續行、%(prefix)、連續兩個斜線、連結或讀不到的檔案），為避免連到其他電腦而沒有執行 git' 'a git setting or pointer file of the repository uses a form that cannot be verified as safe (for example a continuation line, %(prefix), two slashes in a row, a link or an unreadable file); git was not run to avoid connecting to another computer')
    'network-path'       = (Msg '專案本身或它的 git 設定指到網路位置（UNC 路徑或網路磁碟機），為避免連到其他電腦而沒有執行 git' 'the repository, or a path in its git settings, is on the network (UNC path or network drive); git was not run to avoid connecting to another computer')
    'local-refs'         = (Msg '有提交只在本機的 tag 或其他 ref（例如 refs/notes、自訂的 refs/…）上，不在任何遠端追蹤分支' 'has commits that exist only on local tags or other refs (for example refs/notes or custom refs/...), not on any remote-tracking branch')
    'self-remote'        = (Msg '有分支的 upstream 是指回這個專案自己的遠端（例如 git remote add self .），不能證明已推送' 'some branches track a remote that points back at this repository (for example git remote add self .), which does not prove they are pushed')
    'unmerged-branch'    = (Msg '有本機分支還沒合併進預設分支；遠端分支若已刪除（例如 squash merge 後），這些提交可能只剩本機有' 'some local branches are not merged into the default branch; if their remote branches were deleted (for example after a squash merge), those commits may exist only here')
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
    # 執行 git 前先預檢網路路徑（不經過 git）；有就不對這個專案執行任何 git 指令
    $nr = @(Get-PccGitNetworkRiskCached $p)
    if ($nr.Count) { $errorRepos.Add([pscustomobject]@{ Path = $p; Error = (Get-PccNetworkReasonCode $nr); Detail = ($nr -join '; ') }); continue }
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
    # 短檔名（例如 RUNNER~1）與 junction 都還原成實際位置，各處比較路徑時才一致。
    # git 輸出的路徑也要通過白名單（本機固定磁碟）才使用，PowerShell 不會去開啟不符合的路徑
    $top = Get-PccSafeGitOutputPath (ConvertTo-WinPath $lines[0])
    $common = ConvertTo-WinPath $lines[1]
    if ($top -and $common -and $common -notmatch '^([A-Za-z]:|[\\/])') { $common = try { [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($top, $common)) } catch { $null } }
    $common = Get-PccSafeGitOutputPath $common
    if (-not $top -or -not $common) {
        $errorRepos.Add([pscustomobject]@{ Path = $p; Error = 'unverified-paths'; Detail = "unverified: git reported a path that is not an allowed local path ($($lines[0]); $($lines[1]))" })
        continue
    }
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
        if ($line -match '^worktree (.+)$') {
            # 不符合白名單的路徑不還原、不開啟，之後判為保留（unverified-paths）
            $sp = Get-PccSafeGitOutputPath $Matches[1]
            $cur = [ordered]@{ Path = $(if ($sp) { $sp } else { ConvertTo-WinPath $Matches[1] }); Unsafe = (-not $sp); Head = ''; Branch = ''; Detached = $false; Bare = $false; Locked = $false; Prunable = $false }
            $wts.Add($cur); continue
        }
        if (-not $cur) { continue }
        if ($line -match '^HEAD (\w+)') { $cur.Head = $Matches[1] }
        elseif ($line -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] }
        elseif ($line -eq 'detached') { $cur.Detached = $true }
        elseif ($line -eq 'bare') { $cur.Bare = $true }
        elseif ($line -match '^locked') { $cur.Locked = $true }
        elseif ($line -match '^prunable') { $cur.Prunable = $true }
    }
    if (-not $wts.Count) { foreach ($m in $g.Members) { $wts.Add([ordered]@{ Path = $m; Unsafe = $false; Head = ''; Branch = ''; Detached = $false; Bare = $false; Locked = $false; Prunable = $false }) } }
    $main = @($wts | Where-Object { -not $_.Bare })[0]
    $mainPath = if ($main) { $main.Path } else { $any }
    $runIn = if ($main -and -not $main.Unsafe -and (Test-Path -LiteralPath $mainPath)) { $mainPath } else { $any }

    # ---- 遠端（不 fetch：只讀本機設定與遠端追蹤分支） ----
    $remoteNames = Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('remote') -TimeoutSeconds 15).Out
    # 網址從設定讀，不把遠端名稱當成參數傳給 git（名稱可能長得像選項）
    $urls = @{}
    $ul = Invoke-PccGit -Repo $runIn -Arguments @('config', '-z', '--get-regexp', '^remote\..*\.url$') -TimeoutSeconds 15
    foreach ($e in ("$($ul.Out)" -split "`0")) {
        $nl = $e.IndexOf("`n"); if ($nl -lt 0) { continue }
        $k = $e.Substring(0, $nl); if ($k.Length -le 11) { continue }
        $urls[$k.Substring(7, $k.Length - 11)] = $e.Substring($nl + 1)
    }
    $remotes = @(foreach ($rn in $remoteNames) { [pscustomobject]@{ Name = $rn; Url = (Get-RemoteUrlSafe "$($urls[$rn])") } })
    # 網址指回這個專案自己（例如 git remote add self .）的遠端：它的追蹤分支不能證明提交在別的地方
    $selfRemotes = @(foreach ($rn in $remoteNames) {
        $u = "$($urls[$rn])".Trim()
        if (-not $u) { continue }
        if ($u -match '^(?i)file:///?(.*)$') { $u = $Matches[1] }
        elseif ($u -match '^[A-Za-z][\w+.-]*://' -or $u -match '^[^\\/]{2,}:') { continue }   # 其他協定或 host:path
        $lp = try { [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($mainPath, ($u -replace '/', '\'))).TrimEnd('\') } catch { $null }
        if (-not $lp) { continue }
        # junction 或短檔名的別名也還原成實際位置再比較（網路路徑在預檢就已擋下，這裡不會去讀）
        $lpSafe = Get-PccSafeGitOutputPath $lp
        if ($lpSafe) { $lp = $lpSafe }
        $lp2 = $lp -replace '\\\.git$', ''
        if ($lp -ieq $mainPath -or $lp2 -ieq $mainPath -or $lp -ieq $g.Common -or (Test-PccUnder $lp $mainPath) -or (Test-PccUnder $lp $g.Common)) { $rn }
    })
    # 「已在遠端」用的 ref：所有遠端追蹤分支，但不含指回自己的遠端
    # 接在 --remotes 前的 --exclude 樣式不含 refs/remotes/ 前綴
    $remoteArgs = @(foreach ($rn in $selfRemotes) { "--exclude=$rn/*" }) + '--remotes'
    $remoteOf = {
        param([string]$Ref)
        @($remoteNames | Where-Object { $Ref.StartsWith("refs/remotes/$_/") } | Sort-Object Length -Descending)[0]
    }
    # 上次 fetch 的時間：FETCH_HEAD 每個 worktree 各一份（主資料夾在 .git，其他 worktree 在 .git\worktrees\<名稱>），
    # 依檔案內容記錄的網址對應到遠端，只讓那個遠端的追蹤分支採用這個時間
    $normUrl = { param($u) ((("$u" -replace '(?<=://)[^/@\s]+@', '') -replace '\\', '/').TrimEnd('/') -replace '\.git$', '').ToLowerInvariant() }
    $urlRemotes = @{}
    foreach ($rn in $remoteNames) { $nu = & $normUrl $urls[$rn]; if ($nu) { $urlRemotes[$nu] = @($urlRemotes[$nu]) + $rn } }
    $fetchTimes = @{}
    $fhFiles = @([System.IO.Path]::Combine($g.Common, 'FETCH_HEAD'))
    $wtAdmin = [System.IO.Path]::Combine($g.Common, 'worktrees')
    if (Test-Path -LiteralPath $wtAdmin -PathType Container) { $fhFiles += @(Get-ChildItem -LiteralPath $wtAdmin -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.Path]::Combine($_.FullName, 'FETCH_HEAD') }) }
    foreach ($fh in $fhFiles) {
        if (-not (Test-Path -LiteralPath $fh -PathType Leaf)) { continue }
        $ft = (Get-Item -LiteralPath $fh -Force).LastWriteTime
        foreach ($line in @(try { [System.IO.File]::ReadAllLines($fh) } catch { @() })) {
            $ofAt = $line.LastIndexOf(' of ')
            if ($ofAt -lt 0) { continue }
            foreach ($rn in @($urlRemotes[(& $normUrl $line.Substring($ofAt + 4))])) {
                if ($rn -and (-not $fetchTimes[$rn] -or $ft -gt $fetchTimes[$rn])) { $fetchTimes[$rn] = $ft }
            }
        }
    }
    $tracking = @{}
    foreach ($t in (Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('for-each-ref', '--format=%(refname)', 'refs/remotes/') -TimeoutSeconds 30).Out)) { $tracking[$t] = $true }
    # 遠端追蹤分支的紀錄時間：該遠端上次 fetch（FETCH_HEAD）與該分支的 reflog（fetch 或 push 更新它時寫入），取較新的
    $refTime = {
        param([string]$Ref, [string]$Remote)
        $times = @()
        if ($Remote -and $fetchTimes[$Remote]) { $times += $fetchTimes[$Remote] }
        $rl = [System.IO.Path]::Combine($g.Common, 'logs\' + ($Ref -replace '/', '\'))
        if (Test-Path -LiteralPath $rl -PathType Leaf) { $times += (Get-Item -LiteralPath $rl -Force).LastWriteTime }
        if ($times.Count) { ($times | Sort-Object -Descending)[0] } else { $null }
    }
    $remoteCut = (Get-Date).AddDays(-$MaxRemoteAgeDays)
    $newestRecord = $null
    foreach ($rn in $fetchTimes.Keys) { if ($selfRemotes -notcontains $rn -and (-not $newestRecord -or $fetchTimes[$rn] -gt $newestRecord)) { $newestRecord = $fetchTimes[$rn] } }

    # ---- 預設分支（一律用完整的 ref 名稱傳給 git；不採用指回自己的遠端） ----
    $default = ''; $defaultRef = ''
    $realRemotes = @($remoteNames | Where-Object { $selfRemotes -notcontains $_ })
    if ($realRemotes.Count) {
        $dr = if ($realRemotes -contains 'origin') { 'origin' } else { $realRemotes[0] }
        $sym = Invoke-PccGit -Repo $runIn -Arguments @('symbolic-ref', '-q', "refs/remotes/$dr/HEAD") -TimeoutSeconds 15
        if ((Test-HasLine $sym) -and $sym.Out.Trim() -like "refs/remotes/$dr/*") { $defaultRef = $sym.Out.Trim() }
    }
    if (-not $defaultRef) {
        $cands = @(); foreach ($rn in $realRemotes) { $cands += "refs/remotes/$rn/main"; $cands += "refs/remotes/$rn/master" }; $cands += 'refs/heads/main', 'refs/heads/master'
        foreach ($c in $cands) {
            if ((Invoke-PccGit -Repo $runIn -Arguments @('rev-parse', '--verify', '-q', "$c^{commit}") -TimeoutSeconds 15).Code -eq 0) { $defaultRef = $c; break }
        }
    }
    if ($defaultRef) { $default = $defaultRef -replace '^refs/(remotes|heads)/', '' }

    # ---- 分支：和各自的 upstream（本機的遠端追蹤分支）比較 ----
    $merged = @{}
    if ($defaultRef) { foreach ($b in (Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('branch', '--format=%(refname)', '--merged', $defaultRef) -TimeoutSeconds 30).Out)) { $merged[$b] = $true } }
    $branches = New-Object System.Collections.Generic.List[object]
    $refs = Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('for-each-ref', '--format=%(refname)%09%(upstream)%09%(committerdate:iso-strict)', 'refs/heads/') -TimeoutSeconds 30).Out
    foreach ($ref in ($refs | Select-Object -First 300)) {
        $parts = $ref -split "`t"
        $full = $parts[0]; $up = $(if ($parts.Count -gt 1) { $parts[1] } else { '' })
        # upstream 必須是遠端追蹤分支（refs/remotes/…）；指向本機分支的不算
        $status = 'ok'; $ahead = -1; $updated = $null
        $upRemote = if ($up -like 'refs/remotes/*') { & $remoteOf $up } else { $null }
        if (-not $up -or $up -notlike 'refs/remotes/*') { $status = 'no-upstream' }
        elseif ($upRemote -and $selfRemotes -contains $upRemote) { $status = 'self-remote' }
        elseif (-not $tracking.ContainsKey($up)) { $status = 'upstream-gone' }
        else {
            $n = Invoke-PccGit -Repo $runIn -Arguments @('rev-list', '--count', "$up..$full") -TimeoutSeconds 30
            $ahead = if ($n.Code -eq 0) { [int]$n.Out } else { -1 }
            $updated = & $refTime $up $upRemote
            if ($updated -and (-not $newestRecord -or $updated -gt $newestRecord)) { $newestRecord = $updated }
            if ($ahead -ne 0) { $status = 'unpushed' }
            elseif (-not $updated -or $updated -lt $remoteCut) { $status = 'remote-stale' }
        }
        $branches.Add([pscustomobject]@{
            Name = ($full -replace '^refs/heads/', ''); Upstream = ($up -replace '^refs/remotes/', ''); LastCommit = $(if ($parts.Count -gt 2) { $parts[2] } else { '' })
            Status = $status; Unpushed = $ahead; UpstreamUpdated = $(if ($updated) { $updated.ToString('yyyy-MM-ddTHH:mm:ssK') } else { '' }); Merged = [bool]$merged[$full]
        })
    }
    # 不在任何遠端追蹤分支上的提交（本機所有分支合計）
    $tot = Invoke-PccGit -Repo $runIn -Arguments (@('rev-list', '--count', '--branches', '--not') + $remoteArgs) -TimeoutSeconds 60
    $unpushedTotal = if ($tot.Code -eq 0) { [int]$tot.Out } else { -1 }
    # 只在分支以外的本機 ref 上的提交：tag、refs/notes、refs/original、自訂 refs/*、各 worktree 的 HEAD（stash 另外算；refs/prefetch 是遠端的資料）
    $lr = Invoke-PccGit -Repo $runIn -Arguments (@('rev-list', '--count', '--exclude=refs/stash', '--exclude=refs/prefetch/*', '--all', '--not', '--branches') + $remoteArgs) -TimeoutSeconds 60
    $localRefOnly = if ($lr.Code -eq 0) { [int]$lr.Out } else { -1 }
    $remoteStatus = if (-not $remoteNames.Count) { 'no-remote' } elseif (-not $tracking.Count -or -not $realRemotes.Count) { 'none' } elseif (-not $newestRecord -or $newestRecord -lt $remoteCut) { 'stale' } else { 'recorded' }
    $lastFetch = if ($newestRecord) { $newestRecord.ToString('yyyy-MM-ddTHH:mm:ssK') } else { '' }
    $stashCount = (Get-PccGitLines (Invoke-PccGit -Repo $runIn -Arguments @('stash', 'list') -TimeoutSeconds 30).Out).Count

    # ---- 每個 worktree ----
    $wtPaths = @($wts | ForEach-Object { $_.Path })
    $wtOut = New-Object System.Collections.Generic.List[object]
    foreach ($w in $wts) {
        if ($w.Bare) { continue }
        $isMain = ($w.Path -eq $mainPath)
        $exists = if ($w.Unsafe) { $true } else { Test-Path -LiteralPath $w.Path }
        $reasons = New-Object System.Collections.Generic.List[string]
        $info = [ordered]@{
            Path = $w.Path; IsMain = $isMain; Exists = $exists; Branch = $w.Branch; Detached = $w.Detached; Locked = $w.Locked; Prunable = $w.Prunable
            LastCommit = ''; LastWrite = ''; Modified = 0; Untracked = 0; Gitlinks = 0; IgnoredLocal = @(); Links = @(); HeadUnpushed = -1; HeadMerged = $false
            Bytes = [int64]0; Artifacts = @(); ArtifactBytes = [int64]0; Verdict = ''; Tier = ''; Reasons = @(); ReasonText = @()
        }
        $netRisk = if ($w.Unsafe) { @("unverified: git reported a worktree path that is not an allowed local path ($($w.Path))") } elseif ($exists) { @(Get-PccGitNetworkRiskCached $w.Path) } else { @() }
        $walk = $null
        if ($exists -and -not $netRisk.Count) {
            # 大小：不重複計算放在這個資料夾裡的其他 worktree 或專案
            $nested = @(@($wtPaths) + @($allTops) | Select-Object -Unique | Where-Object { $_ -ne $w.Path -and (Test-PccUnder $_ $w.Path) })
            # .git 另外量：fetch、gc 會更新裡面的檔案，不能拿來判斷「最近有沒有在用」
            $dotGit = Join-Path $w.Path '.git'
            $walk = Invoke-PccWalk -Root $w.Path -Skip (@($nested) + $dotGit) -OlderThan $recentCut
            # 執行 git 前，再檢查走訪看到的連結指向哪裡，以及每個 .git 檔（子模組、沒列在 .gitmodules 的 gitlink、node_modules 裡的專案）
            $netRisk = @(Get-PccWalkNetworkRisk $walk)
        }
        if (-not $exists) {
            $info.Verdict = 'prune'; $info.Tier = 'A'; $reasons.Add('missing')
        } elseif ($netRisk.Count) {
            # 這個 worktree 的 .git 檔、設定或裡面的連結指到網路位置或無法確認：不執行任何 git
            $info.Verdict = 'keep'; $info.Tier = ''; $reasons.Add((Get-PccNetworkReasonCode $netRisk))
            if ($walk) { $info.Bytes = [int64]$walk.Bytes; $info.Links = @($walk.LinkSamples | Select-Object -First 5) }
        } else {
            # 走訪不跟進連結，也不會進入找專案時略過的資料夾（例如 node_modules）：在這裡補查連結與藏在裡面的其他 git 專案
            $innerGit = @($walk.GitMarkers | Where-Object { $_ -ne $dotGit })
            $info.Links = @($walk.LinkSamples | Select-Object -First 5)
            $info.Bytes = [int64]$walk.Bytes
            if (Test-Path -LiteralPath $dotGit -PathType Container) { $info.Bytes += [int64](Invoke-PccWalk -Root $dotGit).Bytes }
            $recentChange = ($walk.Bytes -gt $walk.OldBytes)
            $info.LastWrite = $(if ($recentChange) { Msg "最近 $RecentDays 天內" "within $RecentDays days" } else { Msg "超過 $RecentDays 天" "over $RecentDays days ago" })
            $lc = Invoke-PccGit -Repo $w.Path -Arguments @('log', '-1', '--format=%cI') -TimeoutSeconds 15
            if ($lc.Code -eq 0) { $info.LastCommit = $lc.Out.Trim() }
            $hu = Invoke-PccGit -Repo $w.Path -Arguments (@('rev-list', '--count', 'HEAD', '--not') + $remoteArgs) -TimeoutSeconds 30
            $info.HeadUnpushed = if ($hu.Code -eq 0) { [int]$hu.Out } else { -1 }
            if ($defaultRef) { $info.HeadMerged = ((Invoke-PccGit -Repo $w.Path -Arguments @('merge-base', '--is-ancestor', 'HEAD', $defaultRef) -TimeoutSeconds 30).Code -eq 0) }

            if ($walk.CloudOnlyFiles -gt 0) { $reasons.Add('cloud-files') }
            else {
                $state = Get-PccWorktreeState -Path $w.Path -Nested $nested
                if (-not $state.Ok) { $reasons.Add('git-error') }
                $info.Modified = $state.Modified; $info.Untracked = $state.Untracked; $info.Gitlinks = $state.Gitlinks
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
            # Gitlinks：索引裡的子模組或巢狀 repo 指標（status 不檢查子模組，有就一律保留）
            if ($nested.Count -or $innerGit.Count -or $info.Gitlinks) { $reasons.Add('nested-repos') }
            # git worktree remove 會跟進 junction 刪掉外部的資料，有連結就不判為可移除
            if ($walk.SkippedLinks -gt 0) { $reasons.Add('links') }
            if ($isSub) { $reasons.Add('submodule') }
            if ($isMain) {
                # 刪除主資料夾等於刪掉整個 repo：所有分支、stash 都會一起消失
                if (-not $remoteNames.Count) { $reasons.Add('no-remote') }
                # 每個本機分支都要和自己的 upstream 比較；-1 表示無法判斷，一律當成有未推送的提交
                $headSt = @($branches | Where-Object { $_.Name -eq $w.Branch } | ForEach-Object { $_.Status })
                $others = @($branches | Where-Object { $_.Name -ne $w.Branch })
                if ($w.Detached) {
                    $c = Invoke-PccGit -Repo $w.Path -Arguments (@('rev-list', '--count', 'HEAD', '--not', '--branches') + $remoteArgs) -TimeoutSeconds 30
                    if ($c.Code -ne 0 -or [int]$c.Out -gt 0) { $reasons.Add('detached-unique') }
                }
                if ($headSt -contains 'unpushed' -or ($info.HeadUnpushed -ne 0 -and -not $w.Detached)) { $reasons.Add('unpushed') }
                if (@($others | Where-Object Status -eq 'unpushed').Count -or ($unpushedTotal -ne 0 -and -not $reasons.Contains('unpushed'))) { $reasons.Add('branches-unpushed') }
                if ($remoteNames.Count) {
                    if (@($branches | Where-Object Status -eq 'no-upstream').Count) { $reasons.Add('no-upstream') }
                    if (@($branches | Where-Object Status -eq 'upstream-gone').Count) { $reasons.Add('upstream-gone') }
                    if (@($branches | Where-Object Status -eq 'remote-stale').Count -or $remoteStatus -ne 'recorded') { $reasons.Add('remote-stale') }
                }
                if ($refs.Count -gt 300) { $reasons.Add('branches-unchecked') }
                # -1 表示無法判斷，一律保留
                if ($localRefOnly -ne 0) { $reasons.Add('local-refs') }
                if (@($branches | Where-Object Status -eq 'self-remote').Count) { $reasons.Add('self-remote') }
                if (@($branches | Where-Object { -not $_.Merged }).Count) { $reasons.Add('unmerged-branch') }
                if ($stashCount) { $reasons.Add('stash') }
                if (@($wts | Where-Object { -not $_.Bare -and $_.Path -ne $mainPath }).Count) { $reasons.Add('linked-worktrees') }
            } else {
                # 移除 worktree 不會刪除它的分支；只有 HEAD 不在分支上、又沒有其他地方有的提交才會遺失
                if ($w.Detached) {
                    $c = Invoke-PccGit -Repo $w.Path -Arguments (@('rev-list', '--count', 'HEAD', '--not', '--branches') + $remoteArgs) -TimeoutSeconds 30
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
        $info.ReasonText = @($reasons | ForEach-Object { if ($_ -in 'network-path', 'unverified-paths') { "$($reasonText[$_])$(Msg '：' ': ')$($netRisk -join '; ')" } else { $reasonText[$_] } })
        $wtOut.Add([pscustomobject]$info)
    }

    $repos.Add([pscustomobject]@{
        Name = (Split-Path $mainPath -Leaf); MainPath = $mainPath; GitDir = $g.Common; IsSubmodule = $isSub
        Remotes = @($remotes); RemoteStatus = $remoteStatus; LastFetch = $lastFetch; DefaultBranch = $default
        UnpushedTotal = $unpushedTotal; LocalRefOnly = $localRefOnly; SelfRemotes = @($selfRemotes); StashCount = $stashCount; Branches = $branches.ToArray()
        Worktrees = $wtOut.ToArray()
    })
}

foreach ($e in $errorRepos) {
    $repos.Add([pscustomobject]@{
        Name = (Split-Path $e.Path -Leaf); MainPath = $e.Path; GitDir = ''; IsSubmodule = $false; Remotes = @(); RemoteStatus = 'error'; LastFetch = ''; DefaultBranch = ''
        UnpushedTotal = -1; StashCount = 0; Branches = @(); Error = $e.Detail
        Worktrees = @([pscustomobject]@{ Path = $e.Path; IsMain = $true; Exists = $true; Verdict = 'keep'; Tier = ''; Reasons = @($e.Error); ReasonText = @($(if ($e.Error -in 'network-path', 'unverified-paths') { "$($reasonText[$e.Error])$(Msg '：' ': ')$($e.Detail)" } else { $reasonText[$e.Error] })); Bytes = [int64]0; Artifacts = @(); ArtifactBytes = [int64]0 })
    })
}

$allWt = @($repos | ForEach-Object { $_.Worktrees })
$sumOf = { param($list, $prop) $s = [int64]0; foreach ($x in $list) { $s += [int64]$x.$prop }; $s }
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    gitFound = $true; gitVersion = $gitVersion
    # 掃描不 fetch：推送狀態依本機的遠端追蹤分支（上次 fetch 或 push 的紀錄），可能不是最新
    remoteData = [ordered]@{ fetch = $false; networkProtocols = $false; networkPathsSkipped = $true; source = 'local remote-tracking refs'; maxAgeDays = $MaxRemoteAgeDays
        note = (Msg "依上次 fetch 的紀錄判斷，可能不是最新。紀錄超過 $MaxRemoteAgeDays 天或沒有 upstream 的專案主資料夾一律保留；需要最新狀態請自己在專案裡執行 git fetch 後重新掃描。" "Based on the last fetch, which may be out of date. Main folders whose record is older than $MaxRemoteAgeDays days, or that have branches without an upstream, are always kept; for current status run git fetch yourself in the repository and scan again.") }
    recentDays = $RecentDays
    roots = @($rootInfo)
    # 實際找專案的範圍：default 表示用預設的開發資料夾清單；skippedRoots 是沒有掃的位置（在排除清單、網路上或不存在）
    scope = [ordered]@{ default = (-not $Roots); roots = @($rootInfo | ForEach-Object Path); skippedRoots = @($scopeSkipped)
        excludedNames = @($script:PccGitScanSkipNames); excludedPaths = @($excludedPaths) }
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
        (Msg '「已推送」表示分支的提交都在它的 upstream（本機的遠端追蹤分支）上；依上次 fetch 的紀錄，可能不是最新。掃描不會 fetch、不使用網路協定；設定指到網路路徑的專案會跳過。' '"Pushed" means every commit of the branch is on its upstream (the local remote-tracking branch); this is based on the last fetch and may be out of date. The scan does not fetch or use network protocols, and skips repositories whose settings point at network paths.'),
        (Msg '移除 worktree 不會刪除分支；刪除主資料夾則會連同所有分支、stash 一起刪除。' 'Removing a worktree keeps its branch; deleting the main folder deletes every branch and stash with it.'),
        (Msg '專案產物（node_modules、target 等）只在名稱、同層的專案檔與 .gitignore 三者都符合時才列出。' 'Project artifacts (node_modules, target and so on) are listed only when the name, the project file next to it and .gitignore all agree.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'git-projects.json')

$verdictLabel = @{ keep = (Msg '保留' 'keep'); 'keep-artifacts-ok' = (Msg '保留（產物可清）' 'keep (artifacts ok)'); removable = (Msg '可移除' 'removable'); prune = (Msg '清除紀錄' 'prune record') }
if ($Roots) { Msg '掃描範圍（-Roots 指定）：' 'Scanned (from -Roots):' } else { Msg '掃描範圍（預設的開發資料夾；下載、桌面、OneDrive、暫存、AppData 不掃，其他位置用 -Roots 指定）：' 'Scanned (default developer folders; Downloads, Desktop, OneDrive, temp and AppData are not scanned; use -Roots for other places):' }
if ($rootInfo) { foreach ($ri in @($rootInfo)) { "  $($ri.Path)" } } else { Msg '  （沒有找到任何預設的開發資料夾）' '  (none of the default developer folders exist)' }
foreach ($sk in @($scopeSkipped)) { Msg "  略過：$($sk.Path)（$($sk.Reason)）" "  skipped: $($sk.Path) ($($sk.Reason))" }
Msg "找到 $($repos.Count) 個 git 專案、$($allWt.Count) 個資料夾（含 worktree）。" "Found $($repos.Count) git repositories and $($allWt.Count) folders (including worktrees)."
foreach ($r in $repos) {
    $when = if ($r.LastFetch) { $r.LastFetch -replace 'T.*$', '' } else { Msg '時間不明' 'unknown time' }
    $fs = switch ($r.RemoteStatus) {
        'recorded' { Msg "依上次 fetch 的紀錄（$when），可能不是最新" "based on the last fetch ($when); may be out of date" }
        'stale' { Msg "遠端紀錄太舊或時間不明（$when），請自己 git fetch 後重掃" "remote record too old or of unknown age ($when); run git fetch yourself and scan again" }
        'none' { Msg '沒有遠端追蹤分支的紀錄，請自己 git fetch 後重掃' 'no remote-tracking record; run git fetch yourself and scan again' }
        'no-remote' { Msg '沒有遠端' 'no remote' }
        'error' { Msg '沒有執行 git，見下方原因' 'git not run; see the reason below' }
        default { $r.RemoteStatus } }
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
