# 移除 git worktree（不是主資料夾）。預設只預覽，加 -Apply 才會執行。
# -Path：移除一個 worktree。只在它乾淨時才移除：沒有未提交的修改、沒有未追蹤的檔案、沒有被忽略但只存在本機的檔案（例如 .env）、
#        沒有被鎖定、HEAD 不在分支上時也沒有其他地方沒有的提交；裡面也不能有 junction／符號連結、其他 git 專案（任何深度的 .git）
#        或只在雲端的檔案。用 git worktree remove（不加 --force），分支本身會保留。預覽會列出會一起刪掉的被忽略項目與大小。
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

if ($Prune) {
    if (-not $Repo) { Stop-With (Msg '-Prune 需要 -Repo（專案資料夾）' '-Prune needs -Repo (the repository folder)') '' }
    $dry = Invoke-PccGit -Repo $Repo -Arguments @('worktree', 'prune', '--dry-run', '--verbose') -TimeoutSeconds 60
    if ($dry.Code -ne 0) { Stop-With ((Msg 'git 無法讀取這個專案：' 'git could not read this repository: ') + $dry.Err) $Repo }
    $list = @(Get-PccGitLines ("$($dry.Out)`n$($dry.Err)"))
    if (-not $list.Count) { Msg '沒有需要清除的 worktree 紀錄。' 'There are no worktree records to prune.'; $global:LASTEXITCODE = 0; exit 0 }
    $list | ForEach-Object { "  $_" }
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
if (-not (Test-Path -LiteralPath $full -PathType Container)) { Stop-With (Msg "$full 不存在；資料夾已刪除時改用 -Repo <專案> -Prune" "$full does not exist; if the folder is already gone, use -Repo <repository> -Prune") $full }
$rp = Invoke-PccGit -Repo $full -Arguments @('rev-parse', '--path-format=absolute', '--show-toplevel', '--git-dir', '--git-common-dir') -TimeoutSeconds 30
$lines = Get-PccGitLines $rp.Out
if ($rp.Code -ne 0 -or $lines.Count -lt 3) { Stop-With ((Msg '不是 git worktree，或 git 無法讀取：' 'not a git worktree, or git could not read it: ') + $rp.Err) $full }
$top = ConvertTo-WinPath $lines[0]; $gitDir = ConvertTo-WinPath $lines[1]; $common = ConvertTo-WinPath $lines[2]
# 短檔名（例如 RUNNER~1）、junction 都還原成實際位置再比較
$full = Get-PccResolved $full
if ((Get-PccResolved $top) -ne $full) { Stop-With (Msg "這不是 worktree 的最上層資料夾（最上層是 $top）" "this is not the top folder of a worktree (the top is $top)") $full }
if ($gitDir -eq $common) { Stop-With (Msg '這是專案的主資料夾，不是另外建立的 worktree；本工具不會刪除整個專案' 'this is the main folder of the repository, not an added worktree; this tool never deletes a whole repository') $full }

# worktree 清單裡的資訊：鎖定、分支、主資料夾位置
$wl = Invoke-PccGit -Repo $full -Arguments @('worktree', 'list', '--porcelain') -TimeoutSeconds 30
$entries = @(); $cur = $null
foreach ($line in (Get-PccGitLines $wl.Out)) {
    if ($line -match '^worktree (.+)$') { $cur = @{ Path = (ConvertTo-WinPath $Matches[1]); Branch = ''; Detached = $false; Locked = $false; Bare = $false }; $entries += $cur; continue }
    if (-not $cur) { continue }
    if ($line -match '^branch refs/heads/(.+)$') { $cur.Branch = $Matches[1] } elseif ($line -eq 'detached') { $cur.Detached = $true } elseif ($line -match '^locked') { $cur.Locked = $true } elseif ($line -eq 'bare') { $cur.Bare = $true }
}
$me = $entries | Where-Object { (Get-PccResolved $_.Path) -eq $full } | Select-Object -First 1
$mainWt = $entries | Where-Object { -not $_.Bare } | Select-Object -First 1
if (-not $me) { Stop-With (Msg 'git 的 worktree 清單裡找不到這個資料夾' 'git''s worktree list does not include this folder') $full }
if ($me.Locked) { Stop-With (Msg 'worktree 被鎖定（git worktree lock），請先確認為什麼要鎖定' 'the worktree is locked (git worktree lock); check why it was locked first') $full }

$state = Get-PccWorktreeState -Path $full
if (-not $state.Ok) { Stop-With ((Msg '無法讀取 git 狀態：' 'could not read git status: ') + $state.Error) $full }
# 走訪整個 worktree（不跟進連結）。git worktree remove 會跟進 junction 刪掉外部的資料，也會刪掉被忽略資料夾裡的其他 git 專案，所以先檢查
$walk = Invoke-PccWalk -Root $full
$problems = @()
if ($walk.SkippedLinks -gt 0) {
    $ls = @($walk.LinkSamples | Select-Object -First 3) -join ', '
    $problems += (Msg "有 $($walk.SkippedLinks) 個 junction 或符號連結（例如 $ls），git worktree remove 會跟進連結刪掉它指向的資料；請先自行移除這些連結" "it has $($walk.SkippedLinks) junctions or symbolic links (for example $ls); git worktree remove follows them and deletes the data they point to, so remove the links yourself first")
}
$innerGit = @($walk.GitMarkers | Where-Object { $_ -ne (Join-Path $full '.git') })
if ($innerGit.Count) { $problems += (Msg "裡面有其他 git 專案：$(@($innerGit | Select-Object -First 3) -join ', ')" "it contains other git repositories: $(@($innerGit | Select-Object -First 3) -join ', ')") }
if ($walk.CloudOnlyFiles -gt 0) { $problems += (Msg '有只在雲端的檔案（例如 OneDrive）' 'it has cloud-only files (for example OneDrive)') }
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
