# 移除 git worktree（不是主資料夾）。預設只預覽，加 -Apply 才會執行。
# -Path：移除一個 worktree。只在它乾淨時才移除：沒有未提交的修改、沒有未追蹤的檔案、沒有被忽略但只存在本機的檔案（例如 .env）、
#        沒有被鎖定、HEAD 不在分支上時也沒有其他地方沒有的提交；worktree 與它的 git 管理資料夾（<git 目錄>\worktrees\<名稱>）裡
#        都不能有 junction／符號連結，worktree 裡也不能有其他 git 專案（任何深度的 .git 或 bare repo）、只在雲端的檔案或讀不到的資料夾。
#        用 git worktree remove（不加 --force），分支本身會保留。預覽會列出會一起刪掉的被忽略項目與大小。
# -Prune 也會先檢查要刪除的 git 管理資料夾裡沒有連結。
# -Repo 加 -Prune：資料夾已經不在的 worktree，只清掉 git 裡留下的紀錄（git worktree prune）。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [string]$Path,
    [string]$Repo,
    [switch]$Prune,
    [switch]$Apply,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
function ConvertTo-WinPath([string]$P) { if ($P) { ($P -replace '/', '\').TrimEnd('\') } else { $P } }
function Stop-With([string]$Why, [string]$Target) {
    Msg "不移除：$Why" "Not removed: $Why"
    if ($Apply) { Write-PccAction -SessionDir $SessionDir -Category 'git-worktree' -Action $(if ($Prune) { 'worktree-prune' } else { 'worktree-remove' }) -Target $Target -Result 'skipped' -Note $Why }
    $global:LASTEXITCODE = 1
    exit 1
}
function Get-LinkProblem([string]$Dir, [string]$What, $Walk = $null) {
    # git 刪除資料夾時會跟進 junction，把它指向的外部資料一起刪掉：走訪（不跟進連結）找出連結，有就回傳說明。Walk：已經走訪過的結果
    if (-not $Walk -and -not (Test-Path -LiteralPath $Dir -PathType Container)) { return $null }
    $w = if ($Walk) { $Walk } else { Invoke-PccWalk -Root $Dir }
    if ($w.SkippedLinks -gt 0) {
        $ls = @($w.LinkSamples | Select-Object -First 3) -join ', '
        return (Msg "$What 裡有 $($w.SkippedLinks) 個 junction 或符號連結（例如 $ls），git 刪除時會跟進連結刪掉它指向的資料；請先自行移除這些連結" "$What has $($w.SkippedLinks) junctions or symbolic links (for example $ls); git follows them when deleting and removes the data they point to, so remove the links yourself first")
    }
    if ($w.Errors -gt 0) { return (Msg "$What 裡有 $($w.Errors) 個資料夾讀不到，無法確認沒有連結" "$What has $($w.Errors) folders that could not be read, so links cannot be ruled out") }
    return $null
}

if ($Prune) {
    if (-not $Repo) { Stop-With (Msg '-Prune 需要 -Repo（專案資料夾）' '-Prune needs -Repo (the repository folder)') '' }
    # 預檢會讀 git 會讀的設定與指標檔，並走訪 git 資料夾（含 worktrees\<名稱> 管理資料夾）找連結；全部通過才執行 git
    $nr = @(Get-PccGitNetworkRisk -Path $Repo)
    if ($nr.Count) { Stop-With (Msg "專案的 git 設定或資料夾有網路路徑或無法確認的項目（$($nr -join '；')），為避免連到其他電腦而沒有執行 git" "the repository's git settings or folders contain network paths or items that cannot be verified ($($nr -join '; ')); git was not run to avoid connecting to another computer") $Repo }
    $dry = Invoke-PccGit -Repo $Repo -Arguments @('worktree', 'prune', '--dry-run', '--verbose') -TimeoutSeconds 60
    if ($dry.Code -ne 0) { Stop-With ((Msg 'git 無法讀取這個專案：' 'git could not read this repository: ') + $dry.Err) $Repo }
    $list = @(Get-PccGitLines ("$($dry.Out)`n$($dry.Err)"))
    if (-not $list.Count) { Msg '沒有需要清除的 worktree 紀錄。' 'There are no worktree records to prune.'; $global:LASTEXITCODE = 0; exit 0 }
    $list | ForEach-Object { "  $_" }
    # prune 會刪除 <git 目錄>\worktrees\<名稱> 管理資料夾：裡面有連結就不做
    $cd = Invoke-PccGit -Repo $Repo -Arguments @('rev-parse', '--path-format=absolute', '--git-common-dir') -TimeoutSeconds 30
    if ($cd.Code -ne 0 -or -not $cd.Out) { Stop-With ((Msg '無法取得 git 目錄：' 'could not find the git directory: ') + $cd.Err) $Repo }
    # git 輸出的路徑要通過白名單（本機固定磁碟）才開啟
    $commonDir = Get-PccSafeGitOutputPath (@(Get-PccGitLines $cd.Out)[0])
    if (-not $commonDir) { Stop-With (Msg 'git 回報的 git 目錄不是允許的本機路徑' 'the git directory reported by git is not an allowed local path') $Repo }
    foreach ($l in $list) {
        if ($l -match '^Removing (?:worktrees/)?([^:]+):') {
            $p = Get-LinkProblem (Join-Path (Join-Path $commonDir 'worktrees') $Matches[1]) (Msg "worktree 紀錄 $($Matches[1])" "worktree record $($Matches[1])")
            if ($p) { Stop-With $p $Repo }
        }
    }
    if (-not $Apply) { Msg '這是預覽，沒有改動任何東西。確認後加 -Apply 執行。' 'This was a preview; nothing was changed. Add -Apply after confirming.'; $global:LASTEXITCODE = 0; exit 0 }
    $r = Invoke-PccGit -Repo $Repo -Arguments @('worktree', 'prune', '--verbose') -TimeoutSeconds 60
    $res = if ($r.Code -eq 0) { 'done' } else { 'failed' }
    Write-PccAction -SessionDir $SessionDir -Category 'git-worktree' -Action 'worktree-prune' -Target $Repo -Command 'git worktree prune' -Result $res -Reversible 'no' -Evidence ($list -join '; ') -Note $r.Err
    if ($r.Code -eq 0) { Msg '已清除 worktree 紀錄。' 'Pruned the worktree records.' } else { Msg "失敗：$($r.Err)" "Failed: $($r.Err)" }
    $global:LASTEXITCODE = $(if ($r.Code -eq 0) { 0 } else { 1 })
    exit $global:LASTEXITCODE
}

if (-not $Path) { Stop-With (Msg '需要 -Path（worktree 資料夾），或 -Repo 加 -Prune' 'Needs -Path (the worktree folder), or -Repo with -Prune') '' }
$full = try { [System.IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { $Path }
# 在網路位置上、或 git 設定裡有網路路徑：不執行 git（避免連到其他電腦）
$nr = @(Get-PccGitNetworkRisk -Path $full)
if ($nr.Count) { Stop-With (Msg "這個 worktree 或它的專案的 git 設定有網路路徑或無法確認的項目（$($nr -join '；')），為避免連到其他電腦而沒有執行 git" "this worktree or its repository's git settings contain network paths or items that cannot be verified ($($nr -join '; ')); git was not run to avoid connecting to another computer") $full }
if (-not (Test-Path -LiteralPath $full -PathType Container)) { Stop-With (Msg "$full 不存在；資料夾已刪除時改用 -Repo <專案> -Prune" "$full does not exist; if the folder is already gone, use -Repo <repository> -Prune") $full }
# 短檔名（例如 RUNNER~1）、junction 都還原成實際位置再比較
$full = Get-PccResolved $full

# 執行任何 git（包含 status）之前，先走訪整個 worktree（不跟進連結）並檢查：只在雲端的檔案被 git 讀取會觸發下載；
# 讀不到的資料夾無法確認裡面沒有連結；連結、巢狀的 .git（子模組、沒列在 .gitmodules 的 gitlink、node_modules 裡的專案）
# 可能把 git 導到網路位置，git worktree remove 也會跟進 junction 刪掉外部的資料、連同裡面的其他 git 專案一起刪掉
$walk = Invoke-PccWalk -Root $full
if ($walk.CloudOnlyFiles -gt 0) { Stop-With (Msg '有只在雲端的檔案（例如 OneDrive），為避免觸發下載而沒有檢查' 'it has cloud-only files (for example OneDrive); not checked to avoid downloading them') $full }
if ($walk.Errors -gt 0) { Stop-With (Msg "有 $($walk.Errors) 個資料夾讀不到，無法確認裡面沒有連結或其他專案" "$($walk.Errors) folders could not be read, so links and other repositories cannot be ruled out") $full }
$wr = @(Get-PccWalkNetworkRisk $walk)
if ($wr.Count) { Stop-With (Msg "worktree 裡的連結或 .git 檔指到網路位置或無法確認（$($wr -join '；')），為避免連到其他電腦而沒有執行 git" "links or .git files in the worktree point at network locations or cannot be verified ($($wr -join '; ')); git was not run to avoid connecting to another computer") $full }
$problems = @()
$lp = Get-LinkProblem $full (Msg '這個 worktree' 'this worktree') $walk; if ($lp) { $problems += $lp }
$innerGit = @($walk.GitMarkers | Where-Object { $_ -ne (Join-Path $full '.git') })
if ($innerGit.Count) { $problems += (Msg "裡面有其他 git 專案：$(@($innerGit | Select-Object -First 3) -join ', ')" "it contains other git repositories: $(@($innerGit | Select-Object -First 3) -join ', ')") }
if ($problems.Count) { Stop-With ($problems -join (Msg '；' '; ')) $full }

$rp = Invoke-PccGit -Repo $full -Arguments @('rev-parse', '--path-format=absolute', '--show-toplevel', '--git-dir', '--git-common-dir') -TimeoutSeconds 30
$lines = Get-PccGitLines $rp.Out
if ($rp.Code -ne 0 -or $lines.Count -lt 3) { Stop-With ((Msg '不是 git worktree，或 git 無法讀取：' 'not a git worktree, or git could not read it: ') + $rp.Err) $full }
# git 輸出的路徑要通過白名單（本機固定磁碟）才使用與開啟
$top = Get-PccSafeGitOutputPath $lines[0]; $gitDir = Get-PccSafeGitOutputPath $lines[1]; $common = Get-PccSafeGitOutputPath $lines[2]
if (-not $top -or -not $gitDir -or -not $common) { Stop-With (Msg "git 回報的路徑不是允許的本機路徑（$($lines -join '；')）" "git reported a path that is not an allowed local path ($($lines -join '; '))") $full }
if ($top -ne $full) { Stop-With (Msg "這不是 worktree 的最上層資料夾（最上層是 $top）" "this is not the top folder of a worktree (the top is $top)") $full }
if ($gitDir -eq $common) { Stop-With (Msg '這是專案的主資料夾，不是另外建立的 worktree；本工具不會刪除整個專案' 'this is the main folder of the repository, not an added worktree; this tool never deletes a whole repository') $full }

# worktree 清單裡的資訊：鎖定、分支、主資料夾位置
$wl = Invoke-PccGit -Repo $full -Arguments @('worktree', 'list', '--porcelain') -TimeoutSeconds 30
$entries = @(); $cur = $null
foreach ($line in (Get-PccGitLines $wl.Out)) {
    if ($line -match '^worktree (.+)$') { $cur = @{ Path = (ConvertTo-WinPath $Matches[1]); Branch = ''; Detached = $false; Locked = $false; Bare = $false }; $entries += $cur; continue }
    if (-not $cur) { continue }
    if ($line -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] } elseif ($line -eq 'detached') { $cur.Detached = $true } elseif ($line -match '^locked') { $cur.Locked = $true } elseif ($line -eq 'bare') { $cur.Bare = $true }
}
# worktree 清單裡任何一個路徑不是允許的本機路徑就不做（不還原、不開啟）
foreach ($e in $entries) {
    $sp = Get-PccSafeGitOutputPath $e.Path
    if (-not $sp) { Stop-With (Msg "git 的 worktree 清單裡有不是允許的本機路徑：$($e.Path)" "git's worktree list has a path that is not an allowed local path: $($e.Path)") $full }
    $e.Path = $sp
}
$me = $entries | Where-Object { $_.Path -eq $full } | Select-Object -First 1
$mainWt = $entries | Where-Object { -not $_.Bare } | Select-Object -First 1
if (-not $me) { Stop-With (Msg 'git 的 worktree 清單裡找不到這個資料夾' 'git''s worktree list does not include this folder') $full }
if ($me.Locked) { Stop-With (Msg 'worktree 被鎖定（git worktree lock），請先確認為什麼要鎖定' 'the worktree is locked (git worktree lock); check why it was locked first') $full }

# git worktree remove 也會刪掉 git 管理資料夾（<git 目錄>\worktrees\<名稱>）：裡面有連結就不做（預檢已檢查，這裡依 git 回報的位置再確認一次）
$lp = Get-LinkProblem $gitDir (Msg "git 管理資料夾 $gitDir" "the git admin folder $gitDir"); if ($lp) { Stop-With $lp $full }
$state = Get-PccWorktreeState -Path $full
if (-not $state.Ok) { Stop-With ((Msg '無法讀取 git 狀態：' 'could not read git status: ') + $state.Error) $full }
# status 不檢查子模組：索引裡有子模組或巢狀 repo 的指標（gitlink）就不移除
if ($state.Gitlinks) { $problems += (Msg "索引裡有 $($state.Gitlinks) 個子模組或巢狀 repo 的指標（gitlink），沒有檢查它們的狀態" "the index has $($state.Gitlinks) submodule or nested repository pointers (gitlinks) whose state was not checked") }
if ($state.Modified) { $problems += (Msg "$($state.Modified) 個檔案有未提交的修改" "$($state.Modified) files have uncommitted changes") }
if ($state.Untracked) { $problems += (Msg "$($state.Untracked) 個未追蹤的項目" "$($state.Untracked) untracked items") }
if ($state.IgnoredLocal.Count) { $problems += (Msg "被忽略但只存在本機的檔案：$(@($state.IgnoredLocal | Select-Object -First 5) -join ', ')" "ignored files that exist only here: $(@($state.IgnoredLocal | Select-Object -First 5) -join ', ')") }
if ($me.Detached) {
    $c = Invoke-PccGit -Repo $full -Arguments @('rev-list', '--count', 'HEAD', '--not', '--branches', '--remotes') -TimeoutSeconds 30
    if ($c.Code -ne 0 -or [int]$c.Out -gt 0) { $problems += (Msg 'HEAD 不在任何分支上，且有其他地方沒有的提交' 'HEAD is detached and has commits that exist nowhere else') }
}
if ($problems.Count) { Stop-With ($problems -join (Msg '；' '; ')) $full }

$bytes = [int64]$walk.Bytes
$unpushed = Invoke-PccGit -Repo $full -Arguments @('rev-list', '--count', 'HEAD', '--not', '--remotes') -TimeoutSeconds 30
$branchNote = if ($me.Branch) {
    $n = if ($unpushed.Code -eq 0) { [int]$unpushed.Out } else { -1 }
    if ($n -gt 0) { Msg "分支 $($me.Branch) 會保留（有 $n 個提交還沒推送，仍在分支上）" "branch $($me.Branch) is kept (it has $n commits not pushed yet; they stay on the branch)" } else { Msg "分支 $($me.Branch) 會保留" "branch $($me.Branch) is kept" }
} else { Msg 'HEAD 不在分支上（提交都已在其他分支或遠端）' 'HEAD is detached (its commits are on other branches or remotes)' }
# 被忽略、會跟著 worktree 一起刪掉的項目：專案產物，以及 logs、out、tmp、.idea、.vs 這類視為可重新產生的項目。逐項列出大小給使用者確認
$extras = @(
    foreach ($a in $state.ArtifactDirs) { [pscustomobject]@{ Rel = $a.Path.Substring($full.Length).TrimStart('\'); Label = $a.Kind; Bytes = [int64](Invoke-PccWalk -Root $a.Path).Bytes } }
    foreach ($x in $state.Rebuildable) {
        $b = if ($x.IsDir) { [int64](Invoke-PccWalk -Root $x.Path).Bytes } else { [int64](Get-Item -LiteralPath $x.Path -Force -ErrorAction SilentlyContinue).Length }
        [pscustomobject]@{ Rel = $x.Rel.TrimEnd('/'); Label = (Msg '被忽略，視為可重新產生' 'ignored, treated as rebuildable'); Bytes = $b }
    }
)
$extraLines = @($extras | ForEach-Object { "  {0,10}  {1}  ({2})" -f (Format-PccSize $_.Bytes), $_.Rel, $_.Label })
$artNote = if ($extras.Count) { Msg "，含 $($extras.Count) 個被忽略的項目（見下方）" ", including $($extras.Count) ignored items (listed below)" } else { '' }
if (-not $Apply) {
    Msg "[預覽] 會移除 worktree $full（$(Format-PccSize $bytes)$artNote）；$branchNote。" "[Preview] would remove worktree $full ($(Format-PccSize $bytes)$artNote); $branchNote."
    if ($extras.Count) { Msg '以下被 .gitignore 排除的項目會一起刪除，不會進資源回收筒：' 'These git-ignored items are deleted with it and do not go to the Recycle Bin:'; $extraLines }
    Msg '這是預覽，沒有改動任何東西。確認後加 -Apply 執行。' 'This was a preview; nothing was changed. Add -Apply after confirming.'
    $global:LASTEXITCODE = 0; exit 0
}
# 從主資料夾執行，避免在要刪除的資料夾裡執行指令
$runIn = if ($mainWt -and (Test-Path -LiteralPath $mainWt.Path)) { $mainWt.Path } else { $full }
# git worktree remove 內部會執行 git status：用同樣的覆寫參數，不執行 repo 設定裡的 filter 等指令
$guard = Get-PccGitGuard -Repo $full
if (-not $guard.Ok) { Stop-With ((Msg '無法讀取 git 設定：' 'could not read git config: ') + $guard.Error) $full }
$r = Invoke-PccGit -Repo $runIn -Config $guard.Config -Arguments @('worktree', 'remove', $full) -TimeoutSeconds 300
$undo = if ($me.Branch) { "git -C `"$runIn`" worktree add `"$full`" $($me.Branch)" } else { '' }
if ($r.Code -eq 0) {
    $ev = 'clean; not locked; no links; no nested repositories' + $(if ($extras.Count) { '; ignored items removed: ' + (@($extras | ForEach-Object { "$($_.Rel) ($($_.Bytes))" }) -join ', ') } else { '' })
    Write-PccAction -SessionDir $SessionDir -Category 'git-worktree' -Action 'worktree-remove' -Target $full -Command "git worktree remove `"$full`"" -BytesFreed $bytes -Result 'done' -Reversible $(if ($undo) { 'yes' } else { 'no' }) -UndoHint $undo -Evidence $ev -Note $branchNote
    Msg "已移除 worktree $full；$branchNote。" "Removed worktree $full; $branchNote."
    $global:LASTEXITCODE = 0
} else {
    Write-PccAction -SessionDir $SessionDir -Category 'git-worktree' -Action 'worktree-remove' -Target $full -Command "git worktree remove `"$full`"" -Result 'failed' -Note $r.Err
    Msg "移除失敗：$($r.Err)" "Removal failed: $($r.Err)"
    $global:LASTEXITCODE = 1
}
exit $global:LASTEXITCODE
