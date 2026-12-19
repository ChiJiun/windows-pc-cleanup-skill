# 刪除專案產物資料夾（node_modules、target、.venv 等可以重新產生的資料夾）。預設只預覽，加 -Apply 才會刪除。
# 每個資料夾都要同時符合：名稱與同層的專案檔相符（例如 node_modules 旁邊有 package.json）、在 git 專案裡、
# 被 .gitignore 排除、裡面沒有任何被 git 追蹤的檔案、裡面沒有其他 git 專案（任何深度的 .git，或 HEAD＋objects＋refs 的 bare repo）、不是 junction／符號連結、
# 不是系統或受保護的位置。任何一項不符就不刪。刪除時不跟進裡面的連結（只刪連結本身）。
# 刪除是永久的（產物通常很大，資源回收筒放不下）；之後用專案的安裝或建置指令重新產生。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [Parameter(Mandatory)][string[]]$Path,
    [switch]$Apply,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir

$failed = 0
foreach ($p in $Path) {
    $full = try { [System.IO.Path]::GetFullPath($p).TrimEnd('\') } catch { $p }
    $reason = $null
    # 網路位置或專案設定裡有網路路徑：不讀取、不執行 git（避免連到其他電腦）
    $item = $null
    $ur = Get-PccUnsafePathReason $full
    if ($ur) { $reason = Msg "不在本機固定磁碟上，或路徑上的連結指到其他位置（$ur）" "is not on a local fixed drive, or a link on its path points elsewhere ($ur)" }
    else { $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue }
    if ($reason) { }
    elseif (-not $item) { $reason = Msg '不存在' 'does not exist' }
    elseif (-not $item.PSIsContainer) { $reason = Msg '不是資料夾' 'is not a folder' }
    elseif (Test-PccReparsePoint $item) { $reason = Msg '是 junction 或符號連結' 'is a junction or symbolic link' }
    $kind = $null
    if (-not $reason) {
        $kind = Get-PccArtifactKind $full
        if (-not $kind) { $reason = Msg '名稱與同層的專案檔不符合任何一種專案產物' 'its name and the project files next to it do not match any known project artifact' }
    }
    if (-not $reason) { $u = Get-PccTargetUnsafeReason -Path $full -Purpose Recycle; if ($u) { $reason = Msg "位置不安全：$u" "unsafe location: $u" } }
    # 走訪整個資料夾（不跟進連結）：裡面任何深度有 .git（檔案或資料夾）就是另一個 git 專案，可能有還沒推送的提交，不刪
    $walk = $null
    if (-not $reason) {
        $walk = Invoke-PccWalk -Root $full
        if ($walk.GitMarkers.Count) { $reason = Msg "裡面有其他 git 專案：$(@($walk.GitMarkers | Select-Object -First 3) -join ', ')" "contains another git repository: $(@($walk.GitMarkers | Select-Object -First 3) -join ', ')" }
    }
    if (-not $reason) {
        $parent = Split-Path $full -Parent; $leaf = Split-Path $full -Leaf
        # 走訪與預檢都通過後才執行 git（rev-parse、check-ignore、ls-files 只讀專案的設定、索引與上層的 .gitignore，不進入產物資料夾）
        $nr = @(Get-PccGitNetworkRisk -Path $parent)
        if ($nr.Count) { $reason = Msg "專案的 git 設定有網路路徑或無法確認的項目（$($nr -join '；')），為避免連到其他電腦而沒有執行 git" "the repository's git settings contain network paths or items that cannot be verified ($($nr -join '; ')); git was not run to avoid connecting to another computer" }
    }
    if (-not $reason) {
        $w = Invoke-PccGit -Repo $parent -Arguments @('rev-parse', '--is-inside-work-tree') -TimeoutSeconds 30
        if ($w.Code -ne 0 -or $w.Out.Trim() -ne 'true') { $reason = Msg '不在 git 專案裡，無法確認是產物' 'is not inside a git repository, so it cannot be confirmed as an artifact' }
        else {
            $ci = Invoke-PccGit -Repo $parent -Arguments @('check-ignore', '-q', '--', $leaf) -TimeoutSeconds 30
            if ($ci.Code -ne 0) { $reason = Msg '沒有被 .gitignore 排除' 'is not ignored by .gitignore' }
            else {
                $tracked = Invoke-PccGit -Repo $parent -Arguments @('ls-files', '--', $leaf) -TimeoutSeconds 60
                if ($tracked.Code -ne 0 -or $tracked.Out) { $reason = Msg '裡面有被 git 追蹤的檔案' 'contains files tracked by git' }
            }
        }
    }
    if ($reason) {
        $failed++
        Msg "略過 $full：$reason" "Skipped ${full}: $reason"
        if ($Apply) { Write-PccAction -SessionDir $SessionDir -Category 'project-artifacts' -Action 'delete-artifact' -Target $full -Result 'skipped' -Note $reason }
        continue
    }
    $bytes = [int64]$walk.Bytes
    $rebuild = $script:PccArtifactRebuild[$kind]
    if (-not $Apply) {
        Msg "[預覽] 會刪除 $full（$kind，$(Format-PccSize $bytes)）；之後用 $rebuild 重新產生" "[Preview] would delete $full ($kind, $(Format-PccSize $bytes)); rebuild later with $rebuild"
        continue
    }
    try {
        Remove-PccTree -Path $full
        Write-PccAction -SessionDir $SessionDir -Category 'project-artifacts' -Action 'delete-artifact' -Target $full -BytesFreed $bytes -Result 'done' -Reversible 'reinstall' -UndoHint $rebuild -Evidence "kind=$kind; git check-ignore ok; no tracked files; no nested .git"
        Msg "已刪除 $full（$(Format-PccSize $bytes)）" "Deleted $full ($(Format-PccSize $bytes))"
    } catch {
        $failed++
        $left = if (Test-Path -LiteralPath $full) { [int64](Invoke-PccWalk -Root $full).Bytes } else { 0 }
        Write-PccAction -SessionDir $SessionDir -Category 'project-artifacts' -Action 'delete-artifact' -Target $full -BytesFreed ([math]::Max(0, $bytes - $left)) -Result 'partial' -Reversible 'reinstall' -UndoHint $rebuild -Note $_.Exception.Message
        Msg "部分刪除 $full：$($_.Exception.Message)" "Partly deleted ${full}: $($_.Exception.Message)"
    }
}
if (-not $Apply) { Msg '這是預覽，沒有刪除任何東西。確認後加 -Apply 執行。' 'This was a preview; nothing was deleted. Add -Apply after confirming.' }
$global:LASTEXITCODE = $(if ($failed) { 1 } else { 0 })
