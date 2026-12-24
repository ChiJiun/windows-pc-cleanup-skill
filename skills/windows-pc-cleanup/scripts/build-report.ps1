# 產生 HTML 總整報告：清理成果、健康檢查、檔案整理、待決定事項，以及溯源與還原方式。
# 只讀取工作階段資料夾內的檔案；產生單一、完全離線的 HTML（不載入任何外部資源）。
# 報告語言依 -Lang（或工作階段記錄的語言）；動作內容沿用紀錄當下寫入的文字。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [string]$Out,
    [string]$Title,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
if (-not $Out) { $Out = Join-Path $SessionDir 'report.html' }
if (-not $Title) { $Title = Msg '電腦清理與健康檢查報告' 'PC Cleanup and Health Report' }

function Enc([object]$s) { if ($null -eq $s) { return '' }; [System.Net.WebUtility]::HtmlEncode([string]$s) }
function Sz([double]$b) { if ($b -le 0) { return '—' }; Format-PccSize $b }
$bar = Msg '｜' ' | '

$baseline = Read-PccJson (Join-Path $SessionDir 'baseline.json')
$overview = Read-PccJson (Join-Path $SessionDir 'overview.json')
$health = Read-PccJson (Join-Path $SessionDir 'health.json')
$targets = Read-PccJson (Join-Path $SessionDir 'cleanup-targets.json')
$large = Read-PccJson (Join-Path $SessionDir 'large-items.json')
$startup = Read-PccJson (Join-Path $SessionDir 'startup.json')
$sysItems = Read-PccJson (Join-Path $SessionDir 'system-items.json')
$apps = Read-PccJson (Join-Path $SessionDir 'installed-apps.json')
$dev = Read-PccJson (Join-Path $SessionDir 'dev-artifacts.json')
$appData = Read-PccJson (Join-Path $SessionDir 'app-data.json')
$gitProj = Read-PccJson (Join-Path $SessionDir 'git-projects.json')
# scan-git-projects.ps1 與 scan-dev-artifacts.ps1 都找到的建置產物：依正規化後的完整路徑合併，只在 Git 專案表格顯示一次，開發產物的合計扣掉
function Get-PccReportKey([string]$Path) {
    if (-not $Path) { return '' }
    $p = $Path -replace '^\\\\\?\\', ''
    try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
    $p.TrimEnd('\').ToLowerInvariant()
}
$gitArtKeys = @{}
if ($gitProj -and $gitProj.PSObject.Properties['projects']) { foreach ($pr in @($gitProj.projects)) { foreach ($a in @($pr.Artifacts)) { if ($a -and $a.Path) { $gitArtKeys[(Get-PccReportKey $a.Path)] = $true } } } }
$devDup = @{}
if ($dev -and $dev.PSObject.Properties['gitRepoArtifacts'] -and $dev.gitRepoArtifacts) {
    foreach ($g in @($dev.gitRepoArtifacts.items)) { if ($g -and $g.Path) { $k = Get-PccReportKey $g.Path; if ($gitArtKeys.ContainsKey($k)) { $devDup[$k] = $g } } }
}
$actions = @(Read-PccActions $SessionDir)
$nowDrives = @(Get-PccDriveSnapshot)

$resultLabel = @{ done = (Msg '完成' 'Done'); partial = (Msg '部分完成' 'Partial'); skipped = (Msg '略過' 'Skipped'); failed = (Msg '失敗' 'Failed'); pending = (Msg '待決定' 'Pending') }
$revLabel = @{ yes = (Msg '可還原' 'Reversible'); 'recycle-bin' = (Msg '資源回收筒' 'Recycle Bin'); 'undo-script' = (Msg '還原腳本' 'Undo script'); reinstall = (Msg '重新安裝' 'Reinstall'); no = (Msg '不可還原' 'Not reversible') }
$sevLabel = @{ critical = (Msg '嚴重' 'Critical'); warn = (Msg '注意' 'Warning'); info = (Msg '資訊' 'Info') }

$executed = @($actions | Where-Object { $_.result -in 'done', 'partial', 'failed' })
$notDone = @($actions | Where-Object { $_.result -in 'skipped', 'pending' })
$recordedFreed = [int64](($executed | Measure-Object bytesFreed -Sum).Sum)
$findings = if ($health) { @($health.findings) } else { @() }

$sb = New-Object System.Text.StringBuilder
function A([string]$s) { [void]$sb.AppendLine($s) }

$css = @'
:root{--bg:#f7f7f5;--card:#ffffff;--text:#1d1d1b;--muted:#6b6b66;--line:#e3e2dc;--accent:#2f5d8a;--ok:#2e7d4f;--warn:#a86400;--bad:#b3261e;--info:#4a5d73;--chip:#efeee9}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){--bg:#161615;--card:#1f1f1d;--text:#ecebe6;--muted:#a3a29b;--line:#34332f;--accent:#8fb6dd;--ok:#7cc79a;--warn:#e0a54a;--bad:#ef8a80;--info:#a9b8c9;--chip:#2a2a27}}
:root[data-theme="dark"]{--bg:#161615;--card:#1f1f1d;--text:#ecebe6;--muted:#a3a29b;--line:#34332f;--accent:#8fb6dd;--ok:#7cc79a;--warn:#e0a54a;--bad:#ef8a80;--info:#a9b8c9;--chip:#2a2a27}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.6 "Segoe UI","Microsoft JhengHei","Noto Sans TC",system-ui,sans-serif}
main{max-width:1100px;margin:0 auto;padding:32px 16px 64px}h1{font-size:26px;margin:0 0 4px}h2{font-size:19px;margin:40px 0 12px;padding-bottom:6px;border-bottom:1px solid var(--line)}h3{font-size:16px;margin:20px 0 8px}
.meta{color:var(--muted);font-size:13px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin-top:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}.card .k{color:var(--muted);font-size:13px}.card .v{font-size:22px;font-weight:600;margin-top:2px}.card .s{font-size:13px;color:var(--muted)}
.pos{color:var(--ok)}.neg{color:var(--bad)}.tbl{overflow-x:auto;background:var(--card);border:1px solid var(--line);border-radius:10px}
table{border-collapse:collapse;width:100%;font-size:13.5px}th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}th{color:var(--muted);font-weight:600;white-space:nowrap;background:var(--chip)}tr:last-child td{border-bottom:0}
td.num{text-align:right;white-space:nowrap;font-variant-numeric:tabular-nums}code{font-family:Consolas,"Cascadia Mono",monospace;font-size:12.5px;background:var(--chip);padding:1px 5px;border-radius:4px;word-break:break-all}
.chip{display:inline-block;padding:1px 8px;border-radius:999px;font-size:12px;background:var(--chip);white-space:nowrap}.c-critical,.c-failed{color:var(--bad)}.c-warn,.c-partial,.c-pending{color:var(--warn)}.c-info,.c-skipped{color:var(--info)}.c-done{color:var(--ok)}
.finding{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--info);border-radius:8px;padding:10px 14px;margin:8px 0}.finding.critical{border-left-color:var(--bad)}.finding.warn{border-left-color:var(--warn)}.finding .t{font-weight:600}.finding .d,.finding .a{font-size:13.5px;color:var(--muted)}
.note{font-size:13px;color:var(--muted);margin:8px 0}ol,ul{padding-left:22px}li{margin:4px 0}
@media print{body{background:#fff}.card,.tbl,.finding{break-inside:avoid}}
'@

A ('<!doctype html><html lang="{0}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">' -f (Msg 'zh-Hant' 'en'))
A "<title>$(Enc $Title)</title><style>$css</style></head><body><main>"
A "<h1>$(Enc $Title)</h1>"
A (("<div class=""meta"">{0} {1}$bar{2} {3}$bar{4} {5}$bar" -f (Msg '產生時間' 'Generated'), (Enc (Get-Date).ToString('yyyy-MM-dd HH:mm')), (Msg '電腦' 'Computer'), (Enc $env:COMPUTERNAME), (Msg '工作階段開始' 'Session started'), (Enc $(if ($baseline) { $baseline.createdAt } else { Msg '未知' 'unknown' }))) + "skill v$(Enc $script:PccVersion)</div>")
if ($overview) { A ("<div class=""meta"">{0}$bar{1}$bar{2}$bar{3} {4}</div>" -f (Enc $overview.os), (Enc $overview.model), (Enc $overview.cpu), (Msg '記憶體' 'RAM'), (Enc (Sz $overview.ramTotalBytes))) }
if ($baseline -and $baseline.PSObject.Properties['note'] -and $baseline.note) { A ("<p class=""note"">{0}{1}</p>" -f (Msg '起始值說明：' 'About the starting values: '), (Enc $baseline.note)) }

# ---- 摘要 ----
A ('<h2>{0}</h2><div class="grid">' -f (Msg '一、摘要' '1. Summary'))
foreach ($d in $nowDrives) {
    $b = if ($baseline) { $baseline.drives | Where-Object Drive -eq $d.Drive | Select-Object -First 1 } else { $null }
    $k = Msg "$($d.Drive) 可用空間" "$($d.Drive) free space"
    if ($b) {
        $delta = [int64]$d.FreeBytes - [int64]$b.FreeBytes
        $cls = if ($delta -ge 0) { 'pos' } else { 'neg' }
        $sign = if ($delta -ge 0) { '+' } else { '−' }
        A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2} {3}$bar<span class=""{4}"">{5}{6}</span></div></div>" -f (Enc $k), (Enc (Sz $d.FreeBytes)), (Msg '開始時' 'At start'), (Enc (Sz $b.FreeBytes)), $cls, $sign, (Enc (Format-PccSize ([math]::Abs($delta)))))
    } else {
        A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2}</div></div>" -f (Enc $k), (Enc (Sz $d.FreeBytes)), (Msg '沒有開始時的紀錄' 'No starting record'))
    }
}
A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2}</div></div>" -f (Msg '紀錄中的釋放量合計' 'Total freed (recorded)'), (Enc (Sz $recordedFreed)), (Msg '依各動作前後實測加總' 'Sum of measured before/after differences'))
A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2} {3}$bar{4} {5}$bar{6} {7}</div></div>" -f (Msg '已執行的動作' 'Actions executed'), $executed.Count, (Msg '略過' 'Skipped'), @($actions | Where-Object result -eq 'skipped').Count, (Msg '待決定' 'Pending'), @($actions | Where-Object result -eq 'pending').Count, (Msg '失敗' 'Failed'), @($actions | Where-Object result -eq 'failed').Count)
if ($health) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1} {2}</div><div class=""s""><span class=""c-critical"">{3} {4}</span>$bar<span class=""c-warn"">{5} {6}</span>$bar{7} {8}</div></div>" -f (Msg '健康檢查' 'Health check'), $findings.Count, (Msg '項發現' 'findings'), $sevLabel.critical, @($findings | Where-Object Severity -eq 'critical').Count, $sevLabel.warn, @($findings | Where-Object Severity -eq 'warn').Count, $sevLabel.info, @($findings | Where-Object Severity -eq 'info').Count) }
A '</div>'
A ('<p class="note">{0}</p>' -f (Msg '磁碟增減是「現在」與「工作階段開始時」的實測差值；期間若有其他程式寫入（例如下載、編譯、AI 工具暫存），差值會被抵銷。送進資源回收筒的項目在清空前不會釋放空間。' 'Drive changes are measured differences between now and the start of the session; other programs writing at the same time (downloads, builds, AI tool temp files) offset them. Items in the Recycle Bin free no space until it is emptied.'))

# ---- 執行紀錄 ----
A ('<h2>{0}</h2>' -f (Msg '二、清理與變更紀錄' '2. Cleanup and change log'))
if ($executed.Count) {
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th><th>{6}</th></tr></thead><tbody>' -f (Msg '時間' 'Time'), (Msg '類別' 'Category'), (Msg '動作與對象' 'Action and target'), (Msg '釋放' 'Freed'), (Msg '結果' 'Result'), (Msg '還原' 'Undo'), (Msg '證據' 'Evidence'))
    foreach ($a in $executed) {
        $t = try { ([datetime]$a.time).ToString('MM-dd HH:mm') } catch { $a.time }
        $what = "<div>$(Enc $a.action)</div>"
        if ($a.target) { $what += "<div><code>$(Enc $a.target)</code></div>" }
        if ($a.command) { $what += "<div class=""note"">$(Msg '指令：' 'Command: ')<code>$(Enc $a.command)</code></div>" }
        if ($a.note) { $what += "<div class=""note"">$(Enc $a.note)</div>" }
        $undo = "<span class=""chip"">$(Enc $revLabel[$a.reversible])</span>"
        if ($a.undoHint) { $undo += "<div class=""note"">$(Enc $a.undoHint)</div>" }
        A ("<tr><td>{0}</td><td>{1}</td><td>{2}</td><td class=""num"">{3}</td><td><span class=""chip c-{4}"">{5}</span></td><td>{6}</td><td>{7}</td></tr>" -f (Enc $t), (Enc $a.category), $what, (Enc (Sz $a.bytesFreed)), (Enc $a.result), (Enc $resultLabel[$a.result]), $undo, $(if ($a.evidence) { "<code>$(Enc $a.evidence)</code>" } else { '' }))
    }
    A '</tbody></table></div>'
} else { A ('<p class="note">{0}</p>' -f (Msg '這個工作階段沒有執行任何清理或變更。' 'No cleanup or changes were made in this session.')) }

# ---- 待決定與略過 ----
A ('<h2>{0}</h2>' -f (Msg '三、略過與待決定的項目' '3. Skipped and pending items'))
if ($notDone.Count) {
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>{3}</th></tr></thead><tbody>' -f (Msg '狀態' 'Status'), (Msg '類別' 'Category'), (Msg '項目' 'Item'), (Msg '原因與建議' 'Reason and advice'))
    foreach ($a in $notDone) {
        A ("<tr><td><span class=""chip c-{0}"">{1}</span></td><td>{2}</td><td>{3}{4}</td><td>{5}</td></tr>" -f (Enc $a.result), (Enc $resultLabel[$a.result]), (Enc $a.category), (Enc $a.action), $(if ($a.target) { "<div><code>$(Enc $a.target)</code></div>" } else { '' }), (Enc $a.note))
    }
    A '</tbody></table></div>'
} else { A ('<p class="note">{0}</p>' -f (Msg '沒有略過或待決定的項目。' 'No skipped or pending items.')) }

# ---- 健康檢查 ----
A ('<h2>{0}</h2>' -f (Msg '四、軟硬體健康檢查' '4. Hardware and software health'))
if ($health) {
    A ("<p class=""note"">{0} {1}$bar{2}</p>" -f (Msg '檢查時間' 'Checked at'), (Enc $health.collectedAt), (Enc (Msg "已開機 $($health.uptimeHours) 小時" "Up $($health.uptimeHours) hours")))
    if ($findings.Count) {
        foreach ($f in $findings) {
            A ("<div class=""finding {0}""><div class=""t""><span class=""chip c-{0}"">{1}</span> {2}$bar{3}</div>{4}{5}</div>" -f (Enc $f.Severity), (Enc $sevLabel[$f.Severity]), (Enc $f.Area), (Enc $f.Title), $(if ($f.Detail) { "<div class=""d"">$(Enc $f.Detail)</div>" } else { '' }), $(if ($f.Advice) { "<div class=""a"">$(Msg '建議：' 'Advice: ')$(Enc $f.Advice)</div>" } else { '' }))
        }
    } else { A ('<p>{0}</p>' -f (Msg '沒有發現異常。' 'No problems found.')) }
    A '<div class="grid">'
    if ($health.cpu) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}%</div><div class=""s"">{2} {3}%$bar{4} {5}%</div></div>" -f (Msg 'CPU（取樣平均）' 'CPU (sampled average)'), (Enc $health.cpu.totalPercent), (Msg '核心態' 'Kernel'), (Enc $health.cpu.privilegedPercent), (Msg '使用者態' 'User'), (Enc $health.cpu.userPercent)) }
    if ($health.memory) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}%</div><div class=""s"">{2} {3}%</div></div>" -f (Msg '記憶體' 'Memory'), (Enc $health.memory.usedPercent), (Msg '已認可' 'Committed'), (Enc $health.memory.commitPercent)) }
    if ($health.battery) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}%</div><div class=""s"">{2} / {3} mWh</div></div>" -f (Msg '電池健康度' 'Battery health'), (Enc $health.battery.healthPercent), (Enc $health.battery.fullChargeMWh), (Enc $health.battery.designMWh)) }
    foreach ($d in @($health.disks)) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2}</div></div>" -f (Enc $d.Name), (Enc $d.Health), (Enc $d.Status)) }
    if ($health.defender) { A ("<div class=""card""><div class=""k"">Defender</div><div class=""v"">{0}</div><div class=""s"">{1} {2}</div></div>" -f $(if ($health.defender.realTime) { Msg '即時保護開啟' 'Real-time protection on' } else { Msg '即時保護關閉' 'Real-time protection off' }), (Msg '病毒碼' 'Definitions'), (Enc $health.defender.signatureUpdated)) }
    A '</div>'
    if ($health.PSObject.Properties['performanceSettings'] -and $health.performanceSettings) {
        $stLabel = @{ ok = 'OK'; notice = (Msg '建議看一下' 'Worth a look'); unknown = (Msg '無法讀取' 'Unknown') }
        $stClass = @{ ok = 'done'; notice = 'warn'; unknown = 'info' }
        A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>{2}</th><th>{3}</th><th>{4}</th></tr></thead><tbody>' -f (Msg '效能設定（只檢查，未修改）' 'Performance settings (checked only, nothing changed)'), (Msg '項目' 'Item'), (Msg '目前狀態' 'Current state'), (Msg '判斷' 'Assessment'), (Msg '白話建議' 'Plain-language advice'))
        foreach ($p in $health.performanceSettings) { A ("<tr><td>{0}</td><td>{1}</td><td><span class=""chip c-{2}"">{3}</span></td><td>{4}</td></tr>" -f (Enc $p.Name), (Enc $p.Value), $stClass["$($p.Status)"], (Enc $stLabel["$($p.Status)"]), (Enc $p.Advice)) }
        A '</tbody></table></div>'
    }
    if ($health.cpu -and $health.cpu.topProcesses) {
        A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>CPU %</th><th>{2}</th></tr></thead><tbody>' -f (Msg 'CPU 使用最多的程式' 'Top CPU consumers'), (Msg '程式' 'Program'), (Msg '程序數' 'Processes'))
        foreach ($p in ($health.cpu.topProcesses | Select-Object -First 8)) { A ("<tr><td>{0}</td><td class=""num"">{1}</td><td class=""num"">{2}</td></tr>" -f (Enc $p.Name), (Enc $p.CpuPercent), (Enc $p.Instances)) }
        A '</tbody></table></div>'
    }
} else { A ('<p class="note">{0}</p>' -f (Msg '這個工作階段沒有執行健康檢查（health-check.ps1）。' 'No health check (health-check.ps1) was run in this session.')) }

# ---- 記憶體分析（scan-memory.ps1） ----
$memory = Read-PccJson (Join-Path $SessionDir 'memory.json')
if ($memory) {
    $ms = $memory.system
    A ('<h3>{0}</h3><p class="note">{1}</p>' -f (Msg '記憶體分析（只讀取，沒有結束任何程序）' 'Memory analysis (read-only, no process was ended)'), (Enc (Msg "分析時間 $($memory.collectedAt)，耗時 $($memory.seconds) 秒；洩漏取樣 $($memory.sampleSeconds) 秒。結束任何程序前，先確認是誰的、是否有人在用（AI agent session、開發伺服器、編輯器）。預估可釋放量是估計值。" "Analyzed at $($memory.collectedAt) in $($memory.seconds) s; leak sampling $($memory.sampleSeconds) s. Before ending any process, confirm whose it is and whether anyone is using it (AI agent sessions, dev servers, editors). Freeable amounts are estimates.")))
    A '<div class="grid">'
    A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}%</div><div class=""s"">{2} / {3}</div></div>" -f (Msg '已認可（commit）' 'Committed'), (Enc $ms.commitPercent), (Enc (Sz $ms.commitUsedBytes)), (Enc (Sz $ms.commitLimitBytes)))
    A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2} {3}</div></div>" -f (Msg '可用實體記憶體' 'Available physical memory'), (Enc (Sz $ms.ramAvailableBytes)), (Msg '總共' 'Total'), (Enc (Sz $ms.ramTotalBytes)))
    A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2} {3}$bar{4} {5}</div></div>" -f (Msg '核心集區' 'Kernel pools'), (Enc (Sz ([double]$ms.pagedPoolBytes + [double]$ms.nonPagedPoolBytes))), (Msg '分頁' 'Paged'), (Enc (Sz $ms.pagedPoolBytes)), (Msg '非分頁' 'Non-paged'), (Enc (Sz $ms.nonPagedPoolBytes)))
    A ("<div class=""card""><div class=""k"">Standby / Modified</div><div class=""v"">{0}</div><div class=""s"">{1}</div></div>" -f $(if ($ms.listsStatus -eq 'ok') { Enc (Sz $ms.standbyBytes) } else { '—' }), $(if ($ms.listsStatus -eq 'ok') { Enc ('Modified ' + (Sz $ms.modifiedBytes)) } else { Enc (Msg '無法取得' 'Unavailable') }))
    foreach ($pf in @($memory.pageFiles)) { A ("<div class=""card""><div class=""k"">{0}</div><div class=""v"">{1}</div><div class=""s"">{2} {3}$bar{4} {5}</div></div>" -f (Enc (Msg "分頁檔 $($pf.Path)" "Page file $($pf.Path)")), (Enc (Sz $pf.AllocatedBytes)), (Msg '使用中' 'In use'), (Enc (Sz $pf.CurrentUsageBytes)), (Msg '尖峰' 'Peak'), (Enc (Sz $pf.PeakUsageBytes))) }
    A '</div>'
    # 有健康檢查時，記憶體結論已列在上面的發現中；沒有時在這裡列出完整結論
    if (-not $health) {
        foreach ($f in @($memory.findings)) {
            $parts = @(); foreach ($x in @(@((Msg '是誰：' 'Who: '), $f.Who), @((Msg '原因：' 'Why: '), $f.Why), @((Msg '建議：' 'Advice: '), $f.Advice), @((Msg '需要你：' 'Your part: '), $f.UserAction), @((Msg '注意：' 'Caution: '), $f.Caution))) { if ($x[1]) { $parts += "<div class=""d"">$(Enc $x[0])$(Enc $x[1])</div>" } }
            A ("<div class=""finding {0}""><div class=""t""><span class=""chip c-{0}"">{1}</span> {2}</div>{3}</div>" -f (Enc $f.Severity), (Enc $sevLabel[$f.Severity]), (Enc $f.Title), ($parts -join ''))
        }
    }
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>Private</th><th>Working Set</th><th>Handles</th><th>{2}</th></tr></thead><tbody>' -f (Msg '應用程式（子程序歸到根應用）' 'Application (child processes grouped under the root app)'), (Msg '程序數' 'Processes'), (Msg '組成' 'Made up of'))
    foreach ($a in (@($memory.apps) | Where-Object { -not $_.System } | Select-Object -First 12)) {
        $tags = @(); if ($a.Agent) { $tags += 'AI agent' }; if ($a.DevServer) { $tags += (Msg '開發工具' 'dev tool') }; if ($a.Service) { $tags += (Msg 'Windows 服務' 'Windows service') }
        $bd = (@($a.Breakdown) | Select-Object -First 4 | ForEach-Object { "$($_.Name) x$($_.Count) $(Sz $_.PrivateBytes)" }) -join (Msg '、' ', ')
        A ("<tr><td>{0}{1}</td><td class=""num"">{2}</td><td class=""num"">{3}</td><td class=""num"">{4}</td><td class=""num"">{5}</td><td>{6}</td></tr>" -f (Enc $a.Label), $(if ($tags.Count) { ' <span class="chip">' + (Enc ($tags -join ' / ')) + '</span>' } else { '' }), (Enc $a.Processes), (Enc (Sz $a.PrivateBytes)), (Enc (Sz $a.WorkingSetBytes)), (Enc $a.Handles), (Enc $bd))
    }
    A '</tbody></table></div>'
    if (@($memory.orphans).Count) {
        A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>PID</th><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th></tr></thead><tbody>' -f (Msg "父程序已結束的程序（共 $($memory.orphanCount) 個，列前 15 個）" "Processes whose parent exited ($($memory.orphanCount) total, top 15)"), (Msg '程式' 'Program'), (Msg '啟動時間' 'Started'), (Msg '可能來源' 'Likely source'), (Msg '含子程序' 'With children'), (Msg '命令列' 'Command line'))
        foreach ($o in (@($memory.orphans) | Select-Object -First 15)) { A ("<tr><td>{0}</td><td class=""num"">{1}</td><td>{2}</td><td>{3}</td><td class=""num"">{4}</td><td><code>{5}</code></td></tr>" -f (Enc $o.Name), (Enc $o.Pid), (Enc $o.Start), (Enc $(if ($o.LikelyTool) { $o.LikelyTool } else { Msg '不明' 'unknown' })), (Enc (Sz $o.SubtreePrivateBytes)), (Enc $o.Command)) }
        A '</tbody></table></div>'
    }
    if (@($memory.growing).Count) {
        A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>PID</th><th>Private</th><th>MB/{2}</th><th>Handles/{2}</th></tr></thead><tbody>' -f (Msg "取樣 $($memory.sampleSeconds) 秒內持續成長的程序（可能是洩漏，也可能正在工作）" "Processes that kept growing over $($memory.sampleSeconds) s (possible leak, or just busy)"), (Msg '程式' 'Program'), (Msg '分' 'min'))
        foreach ($g in @($memory.growing) | Select-Object -First 10) { A ("<tr><td>{0}</td><td class=""num"">{1}</td><td class=""num"">{2}</td><td class=""num"">{3}</td><td class=""num"">{4}</td></tr>" -f (Enc "$($g.Name)$(if ($g.App) { " ($($g.App))" })"), (Enc $g.Pid), (Enc (Sz $g.PrivateBytes)), (Enc $g.PrivateMBPerMin), (Enc $g.HandlesPerMin)) }
        A '</tbody></table></div>'
    }
}

# ---- 檔案整理 ----
$orgLogs = @(Get-ChildItem -LiteralPath $SessionDir -Filter 'organize-log-*.csv' -ErrorAction SilentlyContinue)
if ($orgLogs.Count) {
    A ('<h2>{0}</h2>' -f (Msg '五、檔案整理' '5. File organization'))
    foreach ($lf in $orgLogs) {
        $rows = @(Import-Csv -LiteralPath $lf.FullName)
        A ("<h3>{0}</h3>" -f (Enc $lf.Name))
        A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th></tr></thead><tbody>' -f (Msg '去向' 'Destination'), (Msg '數量' 'Count'))
        $rows | Where-Object Status -eq 'OK' | Group-Object { if ($_.Action -eq 'Move') { Split-Path (Split-Path $_.Final -Parent) -Leaf } elseif ($script:PccRecycleMarkers -contains $_.Final) { Msg '→ 資源回收筒' '→ Recycle Bin' } else { Msg '→ 隔離資料夾' '→ Quarantine folder' } } | Sort-Object Name | ForEach-Object { A ("<tr><td>{0}</td><td class=""num"">{1}</td></tr>" -f (Enc $_.Name), $_.Count) }
        A '</tbody></table></div>'
        $bad = @($rows | Where-Object Status -ne 'OK')
        if ($bad.Count) { A ('<p class="note">{0}</p>' -f (Enc (Msg "未成功 $($bad.Count) 筆，詳見紀錄檔。" "$($bad.Count) entries did not succeed; see the log file."))) }
    }
}

# ---- 掃描摘要 ----
A ('<h2>{0}</h2>' -f (Msg '六、掃描摘要' '6. Scan summary'))
if ($targets -and $targets.targets) {
    A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th></tr></thead><tbody>' -f (Msg '暫存與快取（掃描當下）' 'Temp files and caches (at scan time)'), (Msg '項目' 'Item'), (Msg '風險' 'Risk'), (Msg '大小' 'Size'), (Msg '實際位置' 'Real location'), (Msg '建議做法' 'Suggested method'))
    foreach ($t in ($targets.targets | Select-Object -First 20)) { A ("<tr><td>{0}</td><td>{1}</td><td class=""num"">{2}</td><td><code>{3}</code></td><td>{4}</td></tr>" -f (Enc $t.Name), (Enc $t.Risk), (Enc (Sz $t.Bytes)), (Enc $t.RealPath), (Enc $t.Method)) }
    A '</tbody></table></div>'
}
if ($appData -and (@($appData.caches).Count -or @($appData.oldVersions).Count -or @($appData.largeData).Count)) {
    A ('<h3>{0}</h3><p class="note">{1}</p>' -f (Msg '依通則找到的項目' 'Items found by general rules'), (Msg '依資料夾名稱與修改時間找到，不是逐一確認過的清單；「官方做法」欄是已知程式自己的清理方式。' 'Found by folder names and modification times, not from a vetted list; the "official method" notes are the app''s own cleanup method where known.'))
    $rows = @()
    foreach ($c in @($appData.caches)) { $rows += [pscustomobject]@{ Kind = (Msg '快取' 'Cache'); Risk = $c.Risk; Bytes = $c.Bytes; Path = $c.Display; How = $c.Method; Hint = $c.Hint; Running = @($c.RunningApps) } }
    foreach ($o in @($appData.oldVersions)) { $rows += [pscustomobject]@{ Kind = (Msg '舊版本' 'Old version'); Risk = $o.Risk; Bytes = $o.Bytes; Path = $o.Display; How = $o.Method; Hint = $o.Hint; Running = @($o.RunningApps) } }
    foreach ($x in @($appData.largeData)) { $rows += [pscustomobject]@{ Kind = (Msg '大型資料' 'Large data'); Risk = $x.Risk; Bytes = $x.Bytes; Path = $x.Display; How = (Msg "$([int]($x.UnusedShare * 100))% 超過 $($appData.unusedDays) 天沒動，由你判斷" "$([int]($x.UnusedShare * 100))% untouched for $($appData.unusedDays) days; your call") + $(if ($x.ContainsListed) { Msg '（含上面已列的快取）' ' (includes caches listed above)' } else { '' }); Hint = $x.Hint; Running = @($x.RunningApps) } }
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>{3}</th><th>{4}</th></tr></thead><tbody>' -f (Msg '類型' 'Type'), (Msg '風險' 'Risk'), (Msg '大小' 'Size'), (Msg '位置' 'Location'), (Msg '建議與官方做法' 'Advice and official method'))
    foreach ($r in $rows) {
        $how = Enc $r.How
        if ($r.Hint) { $how += "<div class=""note"">$(Msg '官方做法：' 'Official method: ')$(Enc $r.Hint)</div>" }
        if ($r.Running.Count) { $how += "<div class=""note"">$(Msg '使用中：' 'In use: ')$(Enc ($r.Running -join ', '))</div>" }
        A ("<tr><td>{0}</td><td>{1}</td><td class=""num"">{2}</td><td><code>{3}</code></td><td>{4}</td></tr>" -f (Enc $r.Kind), (Enc $r.Risk), (Enc (Sz $r.Bytes)), (Enc $r.Path), $how)
    }
    A '</tbody></table></div>'
}
if ($gitProj -and $gitProj.PSObject.Properties['projects'] -and @($gitProj.projects).Count) {
    $gs = $gitProj.summary
    A ('<h3>{0}</h3><p class="note">{1}</p>' -f (Msg 'Git 專案（只列資訊）' 'Git repositories (information only)'), (Enc (Msg "共 $($gs.projects) 個專案，合計 $(Format-PccSize $gs.bytes)，其中專案產物 $(Format-PccSize $gs.artifactBytes)。本工具不對 repo 執行 git，是否已推送請自行確認（例如在專案裡執行 git status、git log --branches --not --remotes；來路不明的專案先不要在裡面執行 git，專案的設定可以讓 git 執行它指定的程式）；本工具不會刪除專案或產物。" "$($gs.projects) repositories, $(Format-PccSize $gs.bytes) in total, of which $(Format-PccSize $gs.artifactBytes) are project artifacts. This tool does not run git in any repository; check yourself whether a repository is pushed (for example git status and git log --branches --not --remotes in that repository; do not run git inside a repository of unknown origin, because its settings can make git run a program it names). This tool never deletes repositories or artifacts.")))
    if ($gitProj.PSObject.Properties['scope'] -and $gitProj.scope) {
        # 實際找專案的範圍（預設只找常見的開發資料夾，不找下載、桌面、OneDrive、暫存、AppData）
        $sc = $gitProj.scope
        $scopeHead = if ($sc.default) { Msg '掃描範圍（預設的開發資料夾；下載、桌面、OneDrive、暫存、AppData 不掃）：' 'Scanned (default developer folders; Downloads, Desktop, OneDrive, temp and AppData are not scanned): ' } else { Msg '掃描範圍（-Roots 指定）：' 'Scanned (from -Roots): ' }
        $scopeList = if (@($sc.roots).Count) { (@($sc.roots) | ForEach-Object { "<code>$(Enc $_)</code>" }) -join ', ' } else { Enc (Msg '（沒有）' '(none)') }
        A ('<p class="note">{0}{1}</p>' -f (Enc $scopeHead), $scopeList)
    }
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>{3}</th></tr></thead><tbody>' -f (Msg '專案' 'Repository'), (Msg '大小' 'Size'), (Msg '最後修改' 'Last modified'), (Msg '可重建的產物與說明' 'Rebuildable artifacts and notes'))
    foreach ($pr in @($gitProj.projects)) {
        $what = "<code>$(Enc $pr.Path)</code><div class=""note"">$(Enc $pr.GitKindText)</div>"
        # pwsh 的 ConvertFrom-Json 會把 ISO 時間字串轉成 DateTime，PS 5.1 則保留字串
        $lw = $pr.LastWrite
        $day = if ($lw -is [datetime]) { $lw.ToString('yyyy-MM-dd') } elseif ($lw) { "$lw" -replace 'T.*$', '' } else { Msg '沒有檔案' 'no files' }
        $notes = @()
        foreach ($a in @($pr.Artifacts)) {
            $rb = if ($a.Rebuild) { ' <span class="note">(' + (Enc $a.Rebuild) + ')</span>' } else { '' }
            $both = ''
            $dk = Get-PccReportKey $a.Path
            if ($devDup.ContainsKey($dk)) {
                $both = ' <span class="chip">' + (Msg '開發產物掃描也找到' 'also found by the build artifact scan') + '</span>'
                # 這一筆不會出現在下方的開發產物表格，所以開發產物掃描給的風險與「程式自管位置」提醒要在這裡顯示
                $dd = $devDup[$dk]
                if ($dd.Risk) { $both += ' <span class="chip">' + (Enc (Msg "風險 $($dd.Risk)" "Risk $($dd.Risk)")) + '</span>' }
                if ($dd.PSObject.Properties['ToolManaged'] -and $dd.ToolManaged) { $both += ' <span class="chip c-warn">' + (Msg '程式自管位置' 'Program-managed location') + '</span> <span class="note">' + (Enc (Msg '可能是其他程式或外掛自己的 git clone，刪除後該程式可能要重新安裝' 'this may be another program''s or plugin''s own git clone; that program may need to be reinstalled after it is deleted')) + '</span>' }
                if ($dd.InUse) { $both += ' <span class="chip c-warn">' + (Msg '使用中' 'In use') + '</span>' }
            }
            $notes += "$(Enc $a.Kind)：<code>$(Enc $a.Path)</code> $(Enc (Sz $a.Bytes))$rb$both"
        }
        if ($pr.Links) { $notes += Enc (Msg "裡面有 $($pr.Links) 個連結，未展開" "$($pr.Links) links inside, not followed") }
        if ($pr.PSObject.Properties['ArtifactsTruncated'] -and $pr.ArtifactsTruncated) { $notes += Enc (Msg '資料夾太多，產物只找了一部分' 'Too many folders; only some artifacts were found') }
        A ("<tr><td>{0}</td><td class=""num"">{1}</td><td>{2}</td><td>{3}</td></tr>" -f $what, (Enc (Sz $pr.Bytes)), (Enc $day), ($notes -join '<br>'))
    }
    A '</tbody></table></div>'
}
if ($sysItems -and $sysItems.items) {
    $sysStatus = @{ ok = ''; partial = (Msg '下限（部分讀不到）' 'Lower bound (partly unreadable)'); 'needs-admin' = (Msg '需要管理員才能查看' 'Needs admin to view'); absent = (Msg '不存在' 'Not present'); error = (Msg '查詢失敗' 'Query failed'); skipped = (Msg '已略過' 'Skipped') }
    A ('<h3>{0}</h3><p class="note">{1}</p><div class="tbl"><table><thead><tr><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th></tr></thead><tbody>' -f (Msg '系統層項目（C 類：由使用者用 Windows 內建功能處理，或需要系統管理員）' 'System items (category C: handled by the user with built-in Windows tools, or needs admin)'), (Msg '這些項目不會被自動清理。分頁檔與交換檔不能刪除，只列出供參考。' 'None of these are cleaned automatically. Page and swap files must not be deleted; they are listed for reference only.'), (Msg '項目' 'Item'), (Msg '大小' 'Size'), (Msg '狀態' 'Status'), (Msg '官方做法與注意事項' 'Official method and caveats'))
    foreach ($i in @($sysItems.items | Where-Object { $_.Status -ne 'absent' })) {
        $how = Enc $i.Method
        if ($i.Note) { $how += "<div class=""note"">$(Enc $i.Note)</div>" }
        if ($i.AdminSteps) { $how += "<div class=""note"">$(Enc $i.AdminSteps)</div>" }
        A ("<tr><td>{0}<div><code>{1}</code></div></td><td class=""num"">{2}</td><td>{3}</td><td>{4}</td></tr>" -f (Enc $i.Name), (Enc $i.Path), $(if ($null -ne $i.Bytes) { Enc (Format-PccSize $i.Bytes) } else { '—' }), (Enc $sysStatus["$($i.Status)"]), $how)
    }
    A '</tbody></table></div>'
}
if ($large -and $large.PSObject.Properties['rootFolders'] -and $large.rootFolders) {
    A ('<h3>{0}</h3>' -f (Msg '各磁碟根目錄的資料夾大小' 'Folder sizes at each drive root'))
    if ($large.PSObject.Properties['rootTotals'] -and $large.rootTotals) {
        $tot = @($large.rootTotals | ForEach-Object { Msg "$($_.Root) 共 $(Format-PccSize $_.Bytes)（$($_.Seconds) 秒；讀不到的資料夾 $($_.UnreadableDirs) 個）" "$($_.Root): $(Format-PccSize $_.Bytes) ($($_.Seconds) s; $($_.UnreadableDirs) unreadable folders)" })
        A ('<p class="note">{0}</p>' -f (Enc (($tot -join $bar) + (Msg '。讀不到的資料夾不計入，數字是下限；Windows 資料夾含硬連結，大小會高估。' '. Unreadable folders are not counted, so these are lower bounds; the Windows folder contains hard links and is overstated.'))))
        A ('<p class="note">{0}</p>' -f (Msg '啟用 Data Deduplication（重複資料刪除）的磁碟區，這裡的大小是檔案的邏輯大小，會高估實際佔用；以磁碟的已用空間為準。' 'On volumes with Data Deduplication enabled, these sizes are logical file sizes and overstate actual usage; go by the drive''s used space.'))
    }
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th></tr></thead><tbody>' -f (Msg '大小' 'Size'), (Msg '資料夾' 'Folder'))
    foreach ($f in ($large.rootFolders | Select-Object -First 20)) { A ("<tr><td class=""num"">{0}</td><td><code>{1}</code>{2}</td></tr>" -f (Enc (Sz $f.Bytes)), (Enc $f.Path), $(if ($f.PSObject.Properties['LooseFiles'] -and $f.LooseFiles) { ' ' + (Msg '（直接放在根目錄的檔案）' '(files directly in the root)') } else { '' })) }
    A '</tbody></table></div>'
}
if ($large -and $large.largeFiles) {
    A ('<h3>{0}</h3><div class="tbl"><table><thead><tr><th>{1}</th><th>{2}</th><th>{3}</th></tr></thead><tbody>' -f (Msg '大型檔案（前 15 個）' 'Large files (top 15)'), (Msg '大小' 'Size'), (Msg '最後修改' 'Last modified'), (Msg '路徑' 'Path'))
    foreach ($l in ($large.largeFiles | Select-Object -First 15)) { A ("<tr><td class=""num"">{0}</td><td>{1}</td><td><code>{2}</code>{3}</td></tr>" -f (Enc (Sz $l.Bytes)), (Enc $l.LastWrite), (Enc $l.Path), $(if ($l.PSObject.Properties['SystemFile'] -and $l.SystemFile) { ' <span class="chip">' + (Msg '系統檔，不能直接刪' 'System file, do not delete') + '</span>' } else { '' })) }
    A '</tbody></table></div>'
}
if ($apps -and $apps.apps) {
    A ('<h3>{0}</h3><p class="note">{1}</p><div class="tbl"><table><thead><tr><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th><th>{6}</th></tr></thead><tbody>' -f (Msg "已安裝程式（共 $($apps.count) 個，依大小列前 20 個）" "Installed programs ($($apps.count) total, largest 20)"), (Msg '只列出，未解除安裝。「最後使用」來自 UserAssist（只記錄從開始功能表、桌面或檔案總管啟動的程式）或 Prefetch（需要系統管理員）；沒有紀錄不代表沒用過。大小標「重疊」的和其他程式共用資料夾，不能相加。' 'Listed only; nothing was uninstalled. "Last used" comes from UserAssist (only launches from Start, the desktop or File Explorer) or Prefetch (needs admin); no record does not mean never used. Sizes marked "overlaps" share a folder with another program and must not be added up.'), (Msg '名稱' 'Name'), (Msg '大小' 'Size'), (Msg '安裝日期' 'Installed'), (Msg '最後使用' 'Last used'), (Msg '發行者' 'Publisher'))
    foreach ($a in ($apps.apps | Select-Object -First 20)) {
        $sz = if ($a.FolderBytes -gt 0) { $a.FolderBytes } elseif ($null -ne $a.EstimatedBytes) { $a.EstimatedBytes } else { 0 }
        $overlap = ($a.PSObject.Properties['InsideFolderOf'] -and $a.InsideFolderOf) -or ($a.PSObject.Properties['SharesFolderWith'] -and @($a.SharesFolderWith).Count)
        $lu = if ($a.LastUsed) { (Msg "$($a.LastUsed.date)（$($a.LastUsed.source)）" "$($a.LastUsed.date) ($($a.LastUsed.source))") } else { Msg '無紀錄' 'No record' }
        A ("<tr><td>{0}</td><td class=""num"">{1}{2}</td><td>{3}</td><td>{4}</td><td>{5}</td></tr>" -f (Enc $a.Name), (Enc (Sz $sz)), $(if ($overlap) { ' <span class="chip">' + (Msg '重疊' 'overlaps') + '</span>' } else { '' }), (Enc $(if ($a.InstallDate) { $a.InstallDate } else { '—' })), (Enc $lu), (Enc $a.Publisher))
    }
    A '</tbody></table></div>'
}
if ($dev -and $dev.PSObject.Properties['items']) {
    $devCat = @{ 'dev-build' = (Msg '建置產物' 'Build artifact'); 'ai-workspace' = (Msg 'AI 工作區' 'AI workspace'); 'image' = (Msg '映像／封存' 'Image/archive') }
    $dt = $dev.totals
    # 和 Git 專案表格重複的產物：不在這裡顯示，合計也扣掉（大小只算一次）
    $dupList = @($devDup.Values)
    $dupBytes = [int64]0; $dupA = [int64]0; $dupB = [int64]0; $dupUseBytes = [int64]0; $dupUse = 0
    foreach ($g in $dupList) { $dupBytes += [int64]$g.Bytes; if ($g.Risk -eq 'A') { $dupA += [int64]$g.Bytes } elseif ($g.Risk -eq 'B') { $dupB += [int64]$g.Bytes }; if ($g.InUse) { $dupUse++; $dupUseBytes += [int64]$g.Bytes } }
    $sum = Msg "合計 $(Format-PccSize ([int64]$dt.bytes - $dupBytes))（巢狀項目只算外層）；風險 A $(Format-PccSize ([int64]$dt.byRisk.A - $dupA))、B $(Format-PccSize ([int64]$dt.byRisk.B - $dupB))；看起來正在使用 $([int]$dt.inUseCount - $dupUse) 項、$(Format-PccSize ([int64]$dt.inUseBytes - $dupUseBytes))。" "Total $(Format-PccSize ([int64]$dt.bytes - $dupBytes)) (nested items counted once); risk A $(Format-PccSize ([int64]$dt.byRisk.A - $dupA)), B $(Format-PccSize ([int64]$dt.byRisk.B - $dupB)); looks in use: $([int]$dt.inUseCount - $dupUse) items, $(Format-PccSize ([int64]$dt.inUseBytes - $dupUseBytes))."
    if ($dupList.Count) { $sum += ' ' + (Msg "另有 $($dupList.Count) 個 git 專案裡的產物（$(Format-PccSize $dupBytes)）兩支掃描都找到，只列在上方「Git 專案」表格（標示「開發產物掃描也找到」），這裡的合計已扣除。" "$($dupList.Count) artifacts inside git repositories ($(Format-PccSize $dupBytes)) were found by both scans; they are shown only in the Git repositories table above (marked ""also found by the build artifact scan"") and are not included in this total.") }
    A ('<h3>{0}</h3><p class="note">{1}</p><p class="note">{2}</p>' -f (Msg '開發產物與 AI 工具工作區（只列出，未清理）' 'Build artifacts and AI tool workspaces (listed only, nothing cleaned)'), (Enc $sum), (Msg '這些項目不會被自動清理。標示「使用中」的項目（正在執行的 session、任務、建置）不能動；其他項目也要先和使用者確認「刪除前要先確認的事」。' 'None of these are cleaned automatically. Items marked "in use" (running sessions, tasks, builds) must not be touched; for the rest, go through the checklist with the user first.'))
    A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>{3}</th><th>{4}</th><th>{5}</th></tr></thead><tbody>' -f (Msg '類別' 'Category'), (Msg '項目與路徑' 'Item and path'), (Msg '大小' 'Size'), (Msg '風險' 'Risk'), (Msg '最後寫入' 'Last write'), (Msg '建議做法與刪除前確認' 'Suggested method and checks'))
    $devShown = @($dev.items | Where-Object { -not $devDup.ContainsKey((Get-PccReportKey $_.Path)) })
    foreach ($d in ($devShown | Select-Object -First 25)) {
        $what = "$(Enc $d.Name)<div><code>$(Enc $d.Path)</code></div>"
        if ($d.InUse) { $what += ' <span class="chip c-warn">' + (Msg '使用中' 'In use') + '</span>' + "<div class=""note"">$(Enc (@($d.InUseReasons) -join '; '))</div>" }
        $how = Enc $d.Method
        if (@($d.CheckBefore).Count) { $how += '<ul>' + ((@($d.CheckBefore) | ForEach-Object { "<li>$(Enc $_)</li>" }) -join '') + '</ul>' }
        A ("<tr><td>{0}</td><td>{1}</td><td class=""num"">{2}</td><td>{3}</td><td>{4}</td><td>{5}</td></tr>" -f (Enc $devCat["$($d.Category)"]), $what, (Enc (Sz $d.Bytes)), (Enc $d.Risk), (Enc $d.LastWrite), $how)
    }
    A '</tbody></table></div>'
    if ($devShown.Count -gt 25) { $rest = @($devShown | Select-Object -Skip 25); $restBytes = [int64]0; foreach ($r in $rest) { $restBytes += [int64]$r.Bytes }; A ('<p class="note">{0}</p>' -f (Enc (Msg "另有 $($rest.Count) 項（$(Format-PccSize $restBytes)）未顯示，完整清單見 dev-artifacts.json。" "$($rest.Count) more items ($(Format-PccSize $restBytes)) are not shown; the full list is in dev-artifacts.json."))) }
    if (@($dev.excludedImages).Count) { A ('<p class="note">{0}</p>' -f (Enc (Msg "另有 $(@($dev.excludedImages).Count) 個正在使用或由程式管理的虛擬磁碟（WSL、Docker、掛載中等）未列入，不要手動刪除。" "$(@($dev.excludedImages).Count) virtual disks in use or managed by a program (WSL, Docker, attached, ...) were left out; do not delete them by hand."))) }
}
if ($startup) {
    $nEn = @($startup.startup | Where-Object State -eq 'enabled').Count; $nDis = @($startup.startup | Where-Object State -eq 'disabled').Count; $nTask = @($startup.scheduledTasks).Count
    A ('<p class="note">{0}</p>' -f (Enc (Msg "開機啟動：啟用 $nEn 項、已停用 $nDis 項；登入/開機觸發的非微軟排程工作 $nTask 項。" "Startup: $nEn enabled, $nDis disabled; $nTask non-Microsoft scheduled tasks triggered at logon/boot.")))
}
if (-not ($targets -or $large -or $startup -or $sysItems -or $apps -or $dev -or $appData -or $gitProj)) { A ('<p class="note">{0}</p>' -f (Msg '沒有掃描資料。' 'No scan data.')) }

# ---- 溯源 ----
A ('<h2>{0}</h2>' -f (Msg '七、溯源方式' '7. Traceability'))
A ("<p>{0}<code>{1}</code></p>" -f (Msg '所有原始資料都在工作階段資料夾：' 'All raw data is in the session folder: '), (Enc $SessionDir))
A '<ol>'
A (Msg '<li><b>每個動作都有一筆紀錄。</b><code>actions.jsonl</code> 一行一筆 JSON，欄位：<code>time</code> 時間、<code>category</code> 類別、<code>action</code> 動作、<code>target</code> 對象路徑、<code>command</code> 實際執行的指令、<code>bytesFreed</code> 實測釋放位元組、<code>result</code> 結果、<code>reversible</code> 可否還原、<code>undoHint</code> 還原方式、<code>evidence</code> 明細檔名、<code>user</code>／<code>host</code> 執行者與電腦。</li>' '<li><b>Every action has a record.</b> <code>actions.jsonl</code> holds one JSON object per line with fields: <code>time</code>, <code>category</code>, <code>action</code>, <code>target</code> (path), <code>command</code> (what actually ran), <code>bytesFreed</code> (measured), <code>result</code>, <code>reversible</code>, <code>undoHint</code>, <code>evidence</code> (detail file name), and <code>user</code>/<code>host</code>.</li>')
A (Msg '<li><b>逐檔明細。</b>刪除舊檔的動作會留下 <code>clean-old-files-*.log</code>（每行：狀態、大小、完整路徑）；檔案整理會留下 <code>organize-plan-*.csv</code>（執行前的計畫）與 <code>organize-log-*.csv</code>（每個檔案的原位置、新位置、狀態）。</li>' '<li><b>Per-file details.</b> Deleting old files leaves <code>clean-old-files-*.log</code> (status, size, full path per line); file organization leaves <code>organize-plan-*.csv</code> (the plan before running) and <code>organize-log-*.csv</code> (original location, new location and status of every file).</li>')
A (Msg '<li><b>掃描與健檢的原始數據。</b><code>baseline.json</code>（開始時的磁碟空間）、<code>overview.json</code>、<code>cleanup-targets.json</code>、<code>large-items.json</code>、<code>system-items.json</code>、<code>installed-apps.json</code>、<code>app-data.json</code>、<code>git-projects.json</code>、<code>startup.json</code>、<code>health.json</code>、<code>battery-report.xml</code>。</li>' '<li><b>Raw scan and health data.</b> <code>baseline.json</code> (free space at the start), <code>overview.json</code>, <code>cleanup-targets.json</code>, <code>large-items.json</code>, <code>system-items.json</code>, <code>installed-apps.json</code>, <code>app-data.json</code>, <code>git-projects.json</code>, <code>startup.json</code>, <code>health.json</code>, <code>battery-report.xml</code>.</li>')
if ($dev) { A (Msg '<li><b>開發產物與 AI 工作區。</b><code>dev-artifacts.json</code>：每一項的路徑、實際佔用、最後寫入、是否使用中與原因、風險、建議做法（<code>Method</code>）與刪除前要確認的事（<code>CheckBefore</code>）。</li>' '<li><b>Build artifacts and AI workspaces.</b> <code>dev-artifacts.json</code>: path, actual size, last write, whether in use and why, risk, suggested method (<code>Method</code>) and the checklist before deleting (<code>CheckBefore</code>) for each item.</li>') }
A (Msg '<li><b>確認檔案沒被改過。</b>下表列出產生報告當下每個檔案的 SHA256；之後若懷疑紀錄被動過，可用 <code>Get-FileHash 檔名 -Algorithm SHA256</code> 比對。</li>' '<li><b>Verify nothing was altered.</b> The table lists each file''s SHA256 when the report was generated; if you suspect a record was changed later, compare with <code>Get-FileHash &lt;file&gt; -Algorithm SHA256</code>.</li>')
A '</ol>'
A ('<div class="tbl"><table><thead><tr><th>{0}</th><th>{1}</th><th>{2}</th><th>SHA256</th></tr></thead><tbody>' -f (Msg '檔案' 'File'), (Msg '大小' 'Size'), (Msg '修改時間' 'Modified'))
Get-ChildItem -LiteralPath $SessionDir -File | Where-Object { $_.FullName -ne $Out } | Sort-Object Name | ForEach-Object {
    $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    A ("<tr><td><code>{0}</code></td><td class=""num"">{1}</td><td>{2}</td><td><code>{3}</code></td></tr>" -f (Enc $_.Name), (Enc (Format-PccSize $_.Length)), (Enc $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')), (Enc $hash))
}
A '</tbody></table></div>'
A ('<h3>{0}</h3><ul>' -f (Msg '如何還原' 'How to undo'))
A ('<li><span class="chip">{0}</span> {1}</li>' -f $revLabel['recycle-bin'], (Msg '打開資源回收筒，對項目按右鍵選「還原」。清空資源回收筒後就無法還原。' 'Open the Recycle Bin, right-click the item and choose Restore. Once the Recycle Bin is emptied it cannot be restored.'))
A ('<li><span class="chip">{0}</span> {1}</li>' -f $revLabel['undo-script'], (Msg '依該筆紀錄的「還原方式」執行 <code>organize-undo.ps1 -Log &lt;紀錄檔&gt; -Apply</code>，會把搬過的檔案逐一搬回原位（先不加 -Apply 可以試跑）。' 'Run <code>organize-undo.ps1 -Log &lt;log file&gt; -Apply</code> as given in the record''s undo hint; it moves files back one by one (omit -Apply for a dry run).'))
A ('<li><span class="chip">{0}</span> {1}</li>' -f $revLabel['reinstall'], (Msg '已解除安裝的軟體需從官方網站或啟動器重新安裝；遊戲與模擬器內的資料不一定能救回。' 'Uninstalled software must be reinstalled from the official site or launcher; data inside games and emulators may not be recoverable.'))
A ('<li><span class="chip">{0}</span> {1}</li>' -f $revLabel['no'], (Msg '快取與暫存檔會由程式自動重建；永久刪除的虛擬機、資源回收筒內容無法救回。' 'Caches and temp files are rebuilt automatically; permanently deleted virtual machines and emptied Recycle Bin contents cannot be recovered.'))
A '</ul>'
A ("<p class=""note"">{0}<code>powershell -ExecutionPolicy Bypass -File build-report.ps1 -SessionDir ""{1}""</code>{2}</p>" -f (Msg '重新產生這份報告：' 'Regenerate this report: '), (Enc $SessionDir), (Msg '。報告含本機路徑與檔名，分享前請自行檢查。' '. The report contains local paths and file names; review it before sharing.'))
A '</main></body></html>'

[System.IO.File]::WriteAllText($Out, $sb.ToString(), (New-Object System.Text.UTF8Encoding $true))
Msg "報告已產生：$Out" "Report generated: $Out"
