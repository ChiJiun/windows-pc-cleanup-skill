# 唯讀：用通則（不是逐一記住每個程式）找出 AppData 與使用者資料夾裡可能可以清理的項目：
#   1. 快取資料夾：名稱就是快取的資料夾（Code Cache、GPUCache、ShaderCache、DXCache、Cache…），以及 .cache 底下的各工具快取。
#   2. 舊版本殘留：同一層裡只差版本號的資料夾（例如 IntelliJIdea2024.1 與 IntelliJIdea2026.3、chromium-1091 與 chromium-1140），
#      最新的一個保留，其他很久沒動過的列出來。
#   3. 大型資料：使用者資料夾裡的大型點資料夾（.ollama、.android…）與 AppData 底下的大型資料夾，附上大小與多久沒動，由使用者判斷。
# 已知有官方清理方式的程式，另外附上官方做法（例如 playwright uninstall、ollama rm）。不刪除任何東西。
# 先執行 scan-cleanup-targets.ps1 的話，已列在那裡的位置不會重複列出。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [int]$MinCacheMB = 50,
    [int]$MinOldVersionMB = 20,
    [int]$MinLargeMB = 1024,
    [int]$MinDotFolderMB = 500,
    # 舊版本資料夾裡所有檔案都超過這麼多天沒動過，才列為可清
    [int]$UnusedDays = 90,
    [int]$Top = 40,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$t0 = Get-Date
$L = $env:LOCALAPPDATA; $R = $env:APPDATA; $U = $env:USERPROFILE
$LL = if ($U) { Join-Path $U 'AppData\LocalLow' } else { $null }
$unusedCut = (Get-Date).AddDays(-$UnusedDays)

# 已由 scan-cleanup-targets 列出的位置（含實際位置），以及 Temp：不重複列
$known = New-Object System.Collections.Generic.List[string]
$ct = Read-PccJson (Join-Path $SessionDir 'cleanup-targets.json')
if ($ct) { foreach ($t in @($ct.targets)) { if ($t.Path) { $known.Add($t.Path) }; if ($t.RealPath) { $known.Add($t.RealPath) } } }
foreach ($t in @($env:TEMP, (Resolve-PccRealPath $env:TEMP))) { if ($t) { $known.Add($t) } }
function Test-Known([string]$P) { foreach ($k in $known) { if ((Test-PccUnder $P $k) -or (Test-PccUnder $k $P)) { return $true } }; $false }

# 正在執行的程式與它們的位置：用來提醒「清理前先關閉」，不必記住每個程式的名稱
$procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path } | ForEach-Object { [pscustomobject]@{ Name = $_.ProcessName; Path = $_.Path } })
function Get-AppFolder([string]$P) {
    # 程式自己的資料夾：AppData\Local 或 Roaming 底下的第一層（Programs 底下則是第二層），或使用者資料夾的點資料夾
    foreach ($root in @((Join-Path $L 'Programs'), $L, $R, $LL, (Join-Path $U '.cache'), $U) | Where-Object { $_ }) {
        if ((Test-PccUnder $P $root) -and $P.Length -gt $root.TrimEnd('\').Length) {
            $rest = $P.Substring($root.TrimEnd('\').Length + 1)
            return (Join-Path $root ($rest.Split('\')[0]))
        }
    }
    Split-Path $P -Parent
}
function Get-RunningFrom([string]$AppFolder) { @($procs | Where-Object { Test-PccUnder $_.Path $AppFolder } | Select-Object -ExpandProperty Name -Unique) }

# 已知程式的官方清理方式（只是附註；找項目本身不依賴這張表）
$officialHints = @(
    @{ match = '\\ms-playwright(\\|$)'; hint = (Msg 'Playwright：在專案裡執行 npx playwright uninstall 移除這個版本用的瀏覽器，或加 --all 移除所有版本的瀏覽器；Playwright 本身也會自動移除不再使用的舊版瀏覽器' 'Playwright: run npx playwright uninstall in a project to remove the browsers that version uses, or add --all to remove them for every version; Playwright also removes unused old browser versions by itself') }
    @{ match = '\\\.ollama(\\|$)'; hint = (Msg 'Ollama：用 ollama ls 查看模型，ollama rm <模型名稱> 移除不用的模型；不要直接刪 models 資料夾裡的檔案（模型之間會共用檔案）' 'Ollama: list models with ollama ls and remove unused ones with ollama rm <model>; do not delete files in the models folder by hand (models share files)') }
    @{ match = '\\JetBrains(\\|$)'; hint = (Msg 'JetBrains IDE：說明 > Delete Leftover IDE Directories 會列出並刪除舊版本的設定與快取；安裝新的主要版本時，超過 180 天沒更新的舊版快取與紀錄檔會自動刪除，設定與外掛資料夾則不會' 'JetBrains IDEs: Help > Delete Leftover IDE Directories lists and removes settings and caches of old versions; when a new major version is installed, caches and logs of old versions not updated for 180 days are removed automatically, but settings and plugins folders are not') }
    @{ match = '\\\.(vscode|cursor|windsurf)(-[\w-]+)?\\extensions(\\|$)'; hint = (Msg '編輯器擴充功能：在編輯器的擴充功能頁面解除安裝；舊版本資料夾通常會在編輯器重新啟動後自動移除' 'Editor extensions: uninstall them from the editor''s Extensions view; old version folders are usually removed after the editor restarts') }
    @{ match = '\\(D3DSCache|NVIDIA\\(DXCache|GLCache)|AMD\\(DxCache|DxcCache|GLCache|VkCache))(\\|$)'; hint = (Msg 'DirectX／顯示卡著色器快取：用「磁碟清理」勾選「DirectX 著色器快取」最安全；刪除後遊戲會重新編譯著色器，前幾次可能卡頓' 'DirectX / GPU shader cache: Disk Cleanup with "DirectX Shader Cache" selected is the safest way; games recompile shaders afterwards and may stutter at first') }
    @{ match = '\\(\.android|Android\\Sdk)(\\|$)'; hint = (Msg 'Android：用 Android Studio 的 Device Manager 刪除不用的模擬器，SDK Manager 移除不用的 SDK 與系統映像' 'Android: delete unused emulators in Android Studio''s Device Manager and remove unused SDKs and system images in SDK Manager') }
    @{ match = '\\Docker(\\|$)'; hint = (Msg 'Docker：先看 docker system df，再用 docker system prune 或 Docker Desktop 的清理功能；不要直接刪 Docker 的資料夾' 'Docker: check docker system df, then use docker system prune or Docker Desktop''s cleanup; do not delete Docker''s folders by hand') }
    @{ match = '\\\.lmstudio(\\|$)'; hint = (Msg 'LM Studio：在 My Models 頁面刪除不用的模型' 'LM Studio: delete unused models on the My Models page') }
    @{ match = '\\\.cache\\huggingface(\\|$)'; hint = (Msg 'Hugging Face：huggingface-cli delete-cache 可以挑選要刪除的模型' 'Hugging Face: huggingface-cli delete-cache lets you pick which models to delete') }
)
function Get-Hint([string]$P) { foreach ($h in $officialHints) { if ($P -match $h.match) { return $h.hint } }; '' }
function Get-Rel([string]$P) {
    foreach ($pair in @(@($L, 'AppData\Local'), @($R, 'AppData\Roaming'), @($LL, 'AppData\LocalLow'), @($U, '~'))) {
        if ($pair[0] -and (Test-PccUnder $P $pair[0])) { return ($pair[1] + $P.Substring($pair[0].TrimEnd('\').Length)) }
    }
    $P
}

# ---- 1. 快取資料夾 ----
# 這些名稱只會是快取（瀏覽器核心、顯示卡著色器）：刪除後程式會自動重建
$engineCaches = @('Code Cache', 'GPUCache', 'GrShaderCache', 'GraphiteDawnCache', 'ShaderCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache',
    'D3DSCache', 'DXCache', 'DxcCache', 'GLCache', 'NV_Cache', 'VkCache', 'cache2')
# 一般的快取名稱：通常可清，但少數程式會在裡面放離線內容，所以由使用者判斷
# Service Worker 的 CacheStorage 是網站的離線快取，可以清，但離線使用的網頁應用程式要重新下載
$genericCaches = @('Cache', 'Caches', 'cache-v2', 'CachedData', 'CachedExtensionVSIXs', 'CachedProfilesData', 'Service Worker')
$cacheSkip = @('Temp', 'Packages', 'Microsoft', 'node_modules', '.git')
$caches = New-Object System.Collections.Generic.List[object]
$seen = @{}
foreach ($root in @($L, $R, $LL) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
    $f = Find-PccNamedItems -Root $root -MaxDepth 7 -Match ($engineCaches + $genericCaches) -SkipNames $cacheSkip -MaxDirs 300000
    foreach ($h in $f.Hits) {
        $p = $h.Path
        if ($seen.ContainsKey($p.ToLowerInvariant()) -or (Test-Known $p)) { continue }
        # Service Worker 只取裡面的 CacheStorage
        if ($h.Name -eq 'Service Worker') {
            $p = Join-Path $p 'CacheStorage'
            # CacheStorage 本身是 junction／符號連結時略過：從連結開始走訪會量到連結指向的其他位置，之後清理也會清到那裡
            $cs = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            if (-not $cs -or -not $cs.PSIsContainer -or (Test-PccReparsePoint $cs)) { continue }
        }
        $seen[$p.ToLowerInvariant()] = $true
        $w = Invoke-PccWalk -Root $p
        if ($w.Bytes -lt ([int64]$MinCacheMB * 1MB)) { continue }
        $engine = $engineCaches -contains $h.Name
        $app = Get-AppFolder $p
        $caches.Add([pscustomobject]@{
            Path = $p; Display = (Get-Rel $p); App = (Split-Path $app -Leaf); AppFolder = $app; Bytes = [int64]$w.Bytes; Files = [int64]$w.Files
            Rule = $(if ($engine) { 'engine-cache' } else { 'cache-name' }); Risk = $(if ($engine) { 'A' } else { 'B' })
            RunningApps = @(Get-RunningFrom $app); Hint = (Get-Hint $p)
            Method = $(if ($engine) { Msg '關閉擁有它的程式後 clear-folder.ps1（會自動重建）' 'Close the app that owns it, then clear-folder.ps1 (rebuilt automatically)' } else { Msg '通常可清：關閉擁有它的程式後 clear-folder.ps1。少數程式會在快取放離線內容，先確認' 'Usually safe: close the app that owns it, then clear-folder.ps1. A few apps keep offline content in their cache, so check first' })
        })
    }
}
# .cache 底下的每個子資料夾都是某個工具的快取（XDG 慣例）
$dotCache = Join-Path $U '.cache'
if (Test-Path -LiteralPath $dotCache) {
    foreach ($d in @(Get-ChildItem -LiteralPath $dotCache -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
        if (Test-Known $d.FullName) { continue }
        $w = Invoke-PccWalk -Root $d.FullName
        if ($w.Bytes -lt ([int64]$MinCacheMB * 1MB)) { continue }
        $caches.Add([pscustomobject]@{
            Path = $d.FullName; Display = (Get-Rel $d.FullName); App = $d.Name; AppFolder = $d.FullName; Bytes = [int64]$w.Bytes; Files = [int64]$w.Files
            Rule = 'dot-cache'; Risk = 'B'; RunningApps = @(); Hint = (Get-Hint $d.FullName)
            Method = (Msg "$($d.Name) 的快取：優先用該工具自己的清除指令；沒有的話確認沒在使用後 clear-folder.ps1" "Cache of $($d.Name): prefer the tool's own clean command; otherwise make sure it is not in use, then clear-folder.ps1")
        })
    }
}

# ---- 2. 舊版本殘留 ----
# 名稱前段（stem）必須以非數字、非「.」結尾，否則純版本號的資料夾（1.9.0、13.0.1）會把開頭的數字當成名稱，被分錯組、比錯大小
$verRe1 = '^(?:(?<stem>.*?[^\d.])[-_ ]?)?v?(?<ver>\d+(?:\.\d+)+)(?<tail>-[A-Za-z][\w-]*)?$'
$verRe2 = '^(?<stem>.+[-_])(?<ver>\d{3,})$'
# 每一段數字補零到同樣長度後依字元序比較：1.10 > 1.9、1.2.1 > 1.2、13.0.1 > 1.9.0
function ConvertTo-VersionKey([string]$V) { (@($V.Split('.') | ForEach-Object { $_.TrimStart('0').PadLeft(20, '0') }) -join '.') }
$parents = New-Object System.Collections.Generic.List[string]
$dotRoots = @(Get-ChildItem -LiteralPath $U -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name.StartsWith('.') -and $_.Name -notin '.ssh', '.gnupg', '.git' -and -not (Test-PccReparsePoint $_) } | ForEach-Object { $_.FullName })
foreach ($root in @($L, $R, (Join-Path $L 'Programs')) + $dotRoots | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
    $parents.Add($root)
    foreach ($c in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) -and $_.Name -notin 'Temp', 'Packages', 'Programs' })) {
        $parents.Add($c.FullName)
        if ($dotRoots -contains $root) { foreach ($g in @(Get-ChildItem -LiteralPath $c.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) { $parents.Add($g.FullName) } }
    }
}
$oldVersions = New-Object System.Collections.Generic.List[object]
foreach ($par in ($parents | Select-Object -Unique)) {
    $groups = @{}
    foreach ($d in @(Get-ChildItem -LiteralPath $par -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
        $m = [regex]::Match($d.Name, $verRe1); if (-not $m.Success) { $m = [regex]::Match($d.Name, $verRe2) }
        if (-not $m.Success) { continue }
        $key = ($m.Groups['stem'].Value.TrimEnd('-', '_', ' ', '.') + '|' + $m.Groups['tail'].Value).ToLowerInvariant()
        if (-not $groups.ContainsKey($key)) { $groups[$key] = New-Object System.Collections.Generic.List[object] }
        $groups[$key].Add([pscustomobject]@{ Dir = $d; Ver = $m.Groups['ver'].Value })
    }
    foreach ($g in $groups.Values) {
        if ($g.Count -lt 2) { continue }
        $sorted = @($g | Sort-Object { ConvertTo-VersionKey $_.Ver } -Descending)
        $newest = $sorted[0]
        foreach ($o in ($sorted | Select-Object -Skip 1)) {
            if (Test-Known $o.Dir.FullName) { continue }
            $w = Invoke-PccWalk -Root $o.Dir.FullName -OlderThan $unusedCut
            if ($w.Bytes -lt ([int64]$MinOldVersionMB * 1MB)) { continue }
            # 只要有一個檔案最近改過，就可能還在用：不列入
            if ($w.OldBytes -lt $w.Bytes) { continue }
            $app = Get-AppFolder $o.Dir.FullName
            $oldVersions.Add([pscustomobject]@{
                Path = $o.Dir.FullName; Display = (Get-Rel $o.Dir.FullName); Version = $o.Ver; Newest = $newest.Dir.Name; NewestVersion = $newest.Ver
                Bytes = [int64]$w.Bytes; Files = [int64]$w.Files; LastWrite = $o.Dir.LastWriteTime.ToString('yyyy-MM-dd')
                Rule = 'old-version'; Risk = 'B'; RunningApps = @(Get-RunningFrom $app); Hint = (Get-Hint $o.Dir.FullName)
                Method = (Msg "有較新的 $($newest.Dir.Name)，這個版本超過 $UnusedDays 天沒有任何檔案變動；確認不再使用舊版後再刪除（優先用程式自己的移除功能）" "A newer $($newest.Dir.Name) exists and no file here changed in $UnusedDays days; delete it only after confirming the old version is no longer used (prefer the app's own removal feature)")
            })
        }
    }
}

# ---- 3. 大型資料 ----
$large = New-Object System.Collections.Generic.List[object]
$candidates = @()
$candidates += @($dotRoots | ForEach-Object { @{ Path = $_; Min = [int64]$MinDotFolderMB * 1MB; Where = 'dot-folder' } })
foreach ($root in @($L, $R) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
    $candidates += @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) -and $_.Name -notin 'Temp' } | ForEach-Object { @{ Path = $_.FullName; Min = [int64]$MinLargeMB * 1MB; Where = 'appdata' } })
}
foreach ($c in $candidates) {
    $w = Invoke-PccWalk -Root $c.Path -OlderThan $unusedCut
    if ($w.Bytes -lt $c.Min) { continue }
    $large.Add([pscustomobject]@{
        Path = $c.Path; Display = (Get-Rel $c.Path); Bytes = [int64]$w.Bytes; Files = [int64]$w.Files
        UnusedBytes = [int64]$w.OldBytes; UnusedShare = $(if ($w.Bytes) { [math]::Round($w.OldBytes / $w.Bytes, 2) } else { 0 })
        Rule = $c.Where; Risk = 'B'; RunningApps = @(Get-RunningFrom $c.Path); Hint = (Get-Hint $c.Path)
        ContainsListed = (@($known | Where-Object { Test-PccUnder $_ $c.Path }).Count -gt 0)
    })
}

$sumOf = { param($list) $s = [int64]0; foreach ($x in $list) { $s += [int64]$x.Bytes }; $s }
$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    unusedDays = $UnusedDays
    durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    caches = @($caches | Sort-Object Bytes -Descending | Select-Object -First $Top)
    oldVersions = @($oldVersions | Sort-Object Bytes -Descending | Select-Object -First $Top)
    largeData = @($large | Sort-Object Bytes -Descending | Select-Object -First $Top)
    totals = [ordered]@{ caches = (& $sumOf $caches); oldVersions = (& $sumOf $oldVersions) }
    notes = @(
        (Msg '這些項目是依名稱與修改時間的通則找到的，不是逐一確認過的清單；清理前看一下 Hint 與 Method。' 'These items were found by general rules on names and modification times, not from a vetted list; check Hint and Method before cleaning.'),
        (Msg '大型資料只列出大小與多久沒動（UnusedShare 是超過期限沒動的比例），由使用者判斷要不要留；ContainsListed 表示裡面有上面已列出的快取，大小會重疊。' 'Large data lists only size and how long it has been untouched (UnusedShare is the share not changed within the period); the user decides. ContainsListed means it contains caches listed elsewhere, so sizes overlap.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'app-data.json')

"{0,-4} {1,10}  {2}" -f (Msg '風險' 'Risk'), (Msg '大小' 'Size'), (Msg '快取資料夾（依名稱找到）' 'Cache folders (found by name)')
foreach ($c in $result.caches) { "{0,-4} {1,10}  {2}{3}" -f $c.Risk, (Format-PccSize $c.Bytes), $c.Display, $(if ($c.RunningApps.Count) { Msg "（使用中：$($c.RunningApps -join ',')）" " (in use: $($c.RunningApps -join ','))" } else { '' }) }
if ($result.oldVersions.Count) {
    Msg "舊版本殘留（超過 $UnusedDays 天沒動、且有較新版本）：" "Old version leftovers (untouched for $UnusedDays days, newer version present):"
    foreach ($o in $result.oldVersions) { "  {0,10}  {1}  ->  {2}" -f (Format-PccSize $o.Bytes), $o.Display, $o.Newest }
}
if ($result.largeData.Count) {
    Msg '大型資料（由使用者判斷）：' 'Large data (for the user to judge):'
    foreach ($x in $result.largeData) { "  {0,10}  {1}  {2}" -f (Format-PccSize $x.Bytes), $x.Display, (Msg "$([int]($x.UnusedShare * 100))% 超過 $UnusedDays 天沒動" "$([int]($x.UnusedShare * 100))% untouched for $UnusedDays days") }
}
$global:LASTEXITCODE = 0
