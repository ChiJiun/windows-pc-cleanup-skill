# 唯讀：盤點常見的暫存與快取位置，標出實際所在磁碟、是否有程式正在使用、風險等級。
param([Parameter(Mandatory)][string]$SessionDir, [int]$OlderThanDays = 7, [switch]$SkipToolQueries, [ValidateSet('zh-TW', 'en')][string]$Lang)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir

function Test-PccToolQueryOnPath {
    # 程式所在的資料夾，是不是 PATH 裡某一個「完整路徑項目」（X:\…、X:/… 或 \\主機\… 開頭）。只比對字串，不碰檔案系統。
    # 項目去掉前後空白與引號、結尾反斜線，正斜線換成反斜線，正規化（. 與 ..）後不分大小寫比對。
    # 相對或不完整的項目（.、空字串、node_modules\.bin、C:foo、\foo、/foo）會依目前資料夾解析，不算。
    param([string]$Exe, [string]$PathValue)
    $dir = try { [System.IO.Path]::GetDirectoryName((ConvertTo-PccLexicalFullPath $Exe)) } catch { $null }
    if (-not $dir) { return $false }
    $dir = $dir.TrimEnd('\')
    foreach ($entry in "$PathValue" -split ';') {
        $p = $entry.Trim().Trim('"').Trim()
        if ($p -match '^[A-Za-z]:[\\/]') { $p = $p.Replace('/', '\') } elseif ($p -notmatch '^\\\\') { continue }
        $n = try { (ConvertTo-PccLexicalFullPath $p).TrimEnd('\') } catch { $null }
        if ($n -and [string]::Equals($n, $dir, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}
function Resolve-PccToolQuery {
    # 找出查詢指令實際會執行的程式。只找 .exe／.cmd／.bat（不執行 .ps1，也不呼叫 python，避免觸發 Microsoft Store 的 python 捷徑）。
    # 只執行「從 PATH 裡的完整路徑項目找到」的程式：PATH 裡有相對或不完整的項目（.、node_modules\.bin、C:foo、\foo）時，
    # 同名的程式會從目前資料夾解析出來，執行它等於執行那個資料夾裡來路不明的程式。
    # 使用者自己以完整路徑放進 PATH 的資料夾一律信任（即使在目前資料夾或某個專案底下）。
    # 可以執行時回傳完整路徑；指令不存在回傳 $null；不能執行時記在 $script:PccToolQuerySkipped（輸出會註明）並回傳 $null，不改找 PATH 後面的同名程式。
    param([string]$Name)
    if ($null -eq $script:PccToolQuerySkipped) { $script:PccToolQuerySkipped = New-Object System.Collections.Generic.List[object] }
    $cmd = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Where-Object { $_.Source -match '\.(exe|cmd|bat)$' } | Select-Object -First 1
    if (-not $cmd) { return $null }
    $exe = "$($cmd.Source)"; $full = $null
    # PATH 的項目是相對路徑時 Get-Command 回傳相對位置；項目是「.」時回傳的卻是完整路徑，所以還要對照 PATH 的項目。
    # 項目用正斜線寫（C:/tools/bin）時回傳的路徑也帶正斜線，一樣是完整路徑（ConvertTo-PccLexicalFullPath 會換成反斜線）
    if ([System.IO.Path]::IsPathRooted($exe) -and $exe -match '^([A-Za-z]:[\\/]|\\\\)') { $full = try { ConvertTo-PccLexicalFullPath $exe } catch { $null } }
    if (-not $full -or -not (Test-PccToolQueryOnPath $full $env:Path)) {
        if (-not @($script:PccToolQuerySkipped | Where-Object { $_.Name -eq $Name }).Count) { $script:PccToolQuerySkipped.Add([pscustomobject]@{ Name = $Name; Path = $exe; Reason = 'relative-path' }) }
        return $null
    }
    $full
}
function Start-PccToolQueryProcess {
    # 用完整路徑啟動一個唯讀的查詢程式，不等待結束。.cmd／.bat 經由 cmd.exe /d /s /c 執行。
    param([string]$Exe, [string[]]$Arguments)
    # 含空白或 cmd 特殊字元（| & < > ^ 括號）的參數加引號：經 cmd.exe 執行時才不會被當成管線或重新導向
    $argLine = ($Arguments | ForEach-Object { if ($_ -match '[\s|&<>^()]') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($Exe -match '\.(cmd|bat)$') { $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'; $psi.Arguments = "/d /s /c `"`"$Exe`" $argLine`"" }
    else { $psi.FileName = $Exe; $psi.Arguments = $argLine }
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
    # 不繼承目前的工作目錄：在專案資料夾執行時，go.mod 的 go 版本或 package.json 的 packageManager 會讓工具自動下載工具鏈，
    # 專案自己的 .npmrc／uv.toml 也會改變查到的位置。改在系統資料夾執行（一般使用者不能寫入），並關閉自動下載與更新檢查。
    $psi.WorkingDirectory = $env:SystemRoot
    $noDownload = @{
        GOTOOLCHAIN = 'local'; COREPACK_ENABLE_NETWORK = '0'; COREPACK_ENABLE_DOWNLOAD_PROMPT = '0'; COREPACK_ENABLE_STRICT = '0'
        NPM_CONFIG_UPDATE_NOTIFIER = 'false'; PIP_DISABLE_PIP_VERSION_CHECK = '1'; UV_OFFLINE = '1'
    }
    foreach ($k in $noDownload.Keys) { $psi.EnvironmentVariables[$k] = $noDownload[$k] }
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        @{ Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    } catch { $null }
}
function Start-PccToolQuery {
    # 啟動唯讀的查詢指令（例如 npm config get cache），不等待結束；所有查詢同時跑，最後再用 Get-PccToolQuery 收結果。
    # 指令不存在、或解析到不能執行的位置（見 Resolve-PccToolQuery）時回傳 $null。
    param([string]$Name, [string[]]$Arguments)
    if ($SkipToolQueries) { return $null }
    $exe = Resolve-PccToolQuery $Name
    if (-not $exe) { return $null }
    Start-PccToolQueryProcess $exe $Arguments
}
$script:queryDeadline = $null
function Get-PccToolQuery {
    # 回傳查詢輸出中最後一行完整路徑；失敗或逾時回傳 $null。所有查詢共用 60 秒期限（conda 版 pip、go 第一次執行可能要十幾秒）。
    param($Query)
    if (-not $Query) { return $null }
    if (-not $script:queryDeadline) { $script:queryDeadline = (Get-Date).AddSeconds(60) }
    $p = $Query.Process
    $left = [int][math]::Max(0, ($script:queryDeadline - (Get-Date)).TotalMilliseconds)
    # 逾時只結束這裡自己啟動的查詢程序，不影響其他程式
    if (-not $p.WaitForExit($left)) { try { $p.Kill() } catch { }; return $null }
    if ($p.ExitCode -ne 0) { return $null }
    $line = @($Query.Out.Result -split "`r?`n" | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ -and $_ -notmatch '[<>|*?]' -and [System.IO.Path]::IsPathRooted($_) }) | Select-Object -Last 1
    if ($line) { try { return [System.IO.Path]::GetFullPath($line) } catch { } }
    return $null
}
function Get-PccToolQueryDockerUsage {
    # docker system df 的結果（每列 Type、Size、Reclaimable）；沒有啟動、失敗或逾時都不回傳東西。
    # 用 Process 執行而不是 &：docker 的結束代碼不會留在 $LASTEXITCODE，變成這支腳本的結束代碼（桌面版以結束代碼判斷成功與否）。
    param([string]$Exe, [int]$TimeoutSeconds = 60)
    $q = Start-PccToolQueryProcess $Exe @('system', 'df', '--format', '{{.Type}}|{{.Size}}|{{.Reclaimable}}')
    if (-not $q) { return }
    # 逾時只結束這裡自己啟動的查詢程序，不影響其他程式
    if (-not $q.Process.WaitForExit($TimeoutSeconds * 1000)) { try { $q.Process.Kill() } catch { }; return }
    if ($q.Process.ExitCode -ne 0) { return }
    $q.Out.Result -split "`r?`n" | Where-Object { $_ } | ForEach-Object { $p = $_ -split '\|'; [pscustomobject]@{ Type = $p[0]; Size = $p[1]; Reclaimable = $p[2] } }
}
# 因為安全理由沒有執行的查詢指令（Name、Path、Reason：relative-path = 不是從 PATH 裡的完整路徑項目找到的）
$script:PccToolQuerySkipped = New-Object System.Collections.Generic.List[object]
# 先把所有查詢一起啟動，下面建清單時才收結果
$queries = @{
    npm = Start-PccToolQuery 'npm' @('config', 'get', 'cache'); pip = Start-PccToolQuery 'pip' @('cache', 'dir'); uv = Start-PccToolQuery 'uv' @('cache', 'dir')
    pnpm = Start-PccToolQuery 'pnpm' @('store', 'path'); yarn = Start-PccToolQuery 'yarn' @('cache', 'dir')
    gocache = Start-PccToolQuery 'go' @('env', 'GOCACHE'); gomod = Start-PccToolQuery 'go' @('env', 'GOMODCACHE')
}

$L = $env:LOCALAPPDATA; $R = $env:APPDATA; $U = $env:USERPROFILE
# risk: A = 快取／暫存，刪除後會自動重建；B = 需要使用者判斷；method 說明建議的清理方式。
# method 含 clear-folder 的 A 類項目，桌面版才會開放自動清理（見下方 Action）；其他一律只能手動或用官方指令。
# procs：清理前要關閉、正在執行時會標示「使用中」的程式（程序名稱，不含 .exe）。
# 系統層的大項目（Windows.old、休眠檔、WinSxS 等）屬於 C 類，由 scan-system-items.ps1 盤點，不放在這裡。
$catalog = New-Object System.Collections.Generic.List[hashtable]
function Add-Target([string]$Id, [string]$Name, [string]$Path, [string]$Risk, [string]$Method, [string[]]$Procs = @()) {
    if ($Path) { $catalog.Add(@{ id = $Id; name = $Name; path = $Path; risk = $Risk; method = $Method; procs = @($Procs) }) }
}
$closeThen = { param($app) Msg "關閉 $app 後 clear-folder.ps1" "Close $app, then clear-folder.ps1" }

Add-Target 'user-temp' (Msg '使用者 Temp（超過 N 天的檔案）' 'User Temp (files older than N days)') $env:TEMP 'A' (Msg 'clean-old-files.ps1，排除仍在使用的工具暫存（例如 claude）' 'clean-old-files.ps1, excluding temp folders of tools still in use (e.g. claude)')
Add-Target 'windows-temp' 'Windows Temp' "$env:SystemRoot\Temp" 'A' (Msg '需要系統管理員；建議用「設定 > 儲存空間 > 暫存檔案」' 'Requires admin; use Settings > Storage > Temporary files')
Add-Target 'wu-download' (Msg 'Windows Update 下載快取' 'Windows Update download cache') "$env:SystemRoot\SoftwareDistribution\Download" 'A' (Msg '需要系統管理員；建議用「設定 > 儲存空間 > 暫存檔案」' 'Requires admin; use Settings > Storage > Temporary files')
Add-Target 'crashdumps' (Msg '程式當機傾印' 'App crash dumps') "$L\CrashDumps" 'A' 'clear-folder.ps1'

# 瀏覽器：每個設定檔（Default、Profile 1…）各有自己的快取。只用資料夾名稱，不讀設定檔顯示名稱（可能是使用者姓名）。
# 第一個設定檔 Default 沿用舊的 id（chrome-cache 等），其他設定檔加上資料夾名稱
$chromium = @(
    @{ key = 'chrome'; app = 'Chrome'; dir = "$L\Google\Chrome\User Data"; procs = @('chrome') },
    @{ key = 'edge'; app = 'Edge'; dir = "$L\Microsoft\Edge\User Data"; procs = @('msedge') },
    @{ key = 'brave'; app = 'Brave'; dir = "$L\BraveSoftware\Brave-Browser\User Data"; procs = @('brave') }
)
foreach ($b in $chromium) {
    if (-not (Test-Path -LiteralPath $b.dir)) { continue }
    $profiles = @(Get-ChildItem -LiteralPath $b.dir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -match '^Profile \d+$' } | Sort-Object { if ($_.Name -eq 'Default') { 0 } else { [int]($_.Name -replace '\D', '') } })
    foreach ($pf in $profiles) {
        $suffix = if ($pf.Name -eq 'Default') { '' } else { '-' + ($pf.Name.ToLowerInvariant() -replace '\s+', '-') }
        $label = if ($pf.Name -eq 'Default') { '' } else { Msg "（$($pf.Name)）" " ($($pf.Name))" }
        Add-Target "$($b.key)-cache$suffix" ((Msg "$($b.app) 快取" "$($b.app) cache") + $label) (Join-Path $pf.FullName 'Cache') 'A' (& $closeThen $b.app) $b.procs
        Add-Target "$($b.key)-code$suffix" ("$($b.app) Code Cache" + $label) (Join-Path $pf.FullName 'Code Cache') 'A' (& $closeThen $b.app) $b.procs
    }
}
# Firefox：快取在 Local 的設定檔資料夾底下（Roaming 的設定檔才是書籤、密碼，不碰）
foreach ($pf in @(Get-ChildItem -LiteralPath "$L\Mozilla\Firefox\Profiles" -Directory -Force -ErrorAction SilentlyContinue)) {
    Add-Target ('firefox-cache-' + $pf.Name.ToLowerInvariant()) ((Msg 'Firefox 快取' 'Firefox cache') + (Msg "（$($pf.Name)）" " ($($pf.Name))")) (Join-Path $pf.FullName 'cache2') 'A' (& $closeThen 'Firefox') @('firefox')
}

Add-Target 'teams-cache' (Msg 'Teams（新版）快取' 'Teams (new) cache') "$L\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams" 'A' (Msg '關閉 Teams 後 clear-folder.ps1；下次開啟可能要重新登入' 'Close Teams, then clear-folder.ps1; you may need to sign in again') @('ms-teams')
Add-Target 'vscode-cache' (Msg 'VS Code 快取' 'VS Code cache') "$R\Code\Cache" 'A' (& $closeThen 'VS Code') @('Code')
Add-Target 'vscode-cached' 'VS Code CachedData' "$R\Code\CachedData" 'A' (& $closeThen 'VS Code') @('Code')
Add-Target 'discord-cache' (Msg 'Discord 快取' 'Discord cache') "$R\discord\Cache" 'A' (& $closeThen 'Discord') @('Discord')
# Slack：官方做法是「說明 > 疑難排解 > 清除快取並重新啟動」；傳統安裝在 Roaming\Slack，Microsoft Store（MSIX）版在 Packages 底下
$slackMethod = Msg 'Slack 內建：說明 > 疑難排解 > 清除快取並重新啟動（官方做法）；或關閉 Slack 後 clear-folder.ps1' 'In Slack: Help > Troubleshooting > Clear Cache and Restart (official); or close Slack, then clear-folder.ps1'
foreach ($sl in @(@{ id = 'slack'; dir = "$R\Slack" }, @{ id = 'slack-store'; dir = "$L\Packages\com.tinyspeck.slackdesktop_8yrtsj140pw4g\LocalCache\Roaming\Slack" })) {
    Add-Target "$($sl.id)-cache" (Msg 'Slack 快取' 'Slack cache') (Join-Path $sl.dir 'Cache') 'A' $slackMethod @('slack')
    Add-Target "$($sl.id)-code" 'Slack Code Cache' (Join-Path $sl.dir 'Code Cache') 'A' $slackMethod @('slack')
}
# Spotify：快取資料夾也可能放離線下載的歌曲，只能用 Spotify 內建的清除快取
$spotifyMethod = Msg 'Spotify 內建：設定 > 儲存空間 > 清除快取（官方做法）。不要直接刪資料夾，裡面可能有離線下載的歌曲' 'In Spotify: Settings > Storage > Clear cache (official). Do not delete the folder directly; it may hold downloaded songs'
Add-Target 'spotify-storage' (Msg 'Spotify 快取' 'Spotify cache') "$L\Spotify\Storage" 'B' $spotifyMethod @('Spotify')
Add-Target 'spotify-store' (Msg 'Spotify 快取（Microsoft Store 版）' 'Spotify cache (Microsoft Store)') "$L\Packages\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\LocalCache\Spotify\Data" 'B' $spotifyMethod @('Spotify')
# Zoom：data 放設定、登入資訊與本機聊天紀錄（加密資料庫），不是快取；logs 只是紀錄檔
Add-Target 'zoom-data' (Msg 'Zoom 本機資料（設定與聊天紀錄）' 'Zoom local data (settings and chat history)') "$R\Zoom\data" 'B' (Msg '不建議清理：內含設定、登入資訊與本機聊天紀錄，Zoom 沒有提供官方的清除方式；確定不需要時才由使用者自己處理' 'Not recommended: holds settings, sign-in data and local chat history, and Zoom documents no official way to clear it; only the user should remove it, and only if none of it is needed') @('Zoom')
Add-Target 'zoom-logs' (Msg 'Zoom 紀錄檔' 'Zoom logs') "$R\Zoom\logs" 'A' (& $closeThen 'Zoom') @('Zoom')
# Steam 著色器快取：每個遊戲庫都有一份
$steamPath = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction SilentlyContinue).SteamPath
if ($steamPath) {
    $steamPath = $steamPath -replace '/', '\'
    $libs = @($steamPath)
    $vdf = Join-Path $steamPath 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) { $libs += @([regex]::Matches([System.IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value -replace '\\\\', '\' }) }
    $i = 0
    foreach ($lib in ($libs | Where-Object { $_ } | Select-Object -Unique)) {
        $i++
        Add-Target $(if ($i -eq 1) { 'steam-shadercache' } else { "steam-shadercache-$i" }) ((Msg 'Steam 著色器快取' 'Steam shader cache') + $(if ($i -gt 1) { Msg "（遊戲庫 $i）" " (library $i)" } else { '' })) (Join-Path $lib 'steamapps\shadercache') 'A' `
            (Msg '關閉 Steam 與遊戲後 clear-folder.ps1；遊戲下次開啟會重新下載或編譯著色器，前幾次可能卡頓' 'Close Steam and games, then clear-folder.ps1; games re-download or recompile shaders next time and may stutter at first') @('steam')
    }
}

Add-Target 'hf-cache' (Msg 'Hugging Face 模型快取' 'Hugging Face model cache') "$U\.cache\huggingface" 'A' (Msg 'clear-folder.ps1；之後用到模型會重新下載' 'clear-folder.ps1; models are re-downloaded when needed')
Add-Target 'conda-pkgs' (Msg 'conda 套件快取' 'conda package cache') "$U\anaconda3\pkgs" 'A' (Msg 'conda clean --all -y（官方指令）。注意：可能與環境共用硬連結，實際釋放量要以前後磁碟空間比較' 'conda clean --all -y (official command). Note: may share hard links with environments; measure actual savings by comparing free space before and after')
Add-Target 'miniconda-pkgs' (Msg 'miniconda 套件快取' 'miniconda package cache') "$U\miniconda3\pkgs" 'A' 'conda clean --all -y'

# 套件管理器：快取位置可以被設定到別處，先用官方指令查實際位置；指令不存在或失敗時用預設位置。
# 這些都用官方指令清理（桌面版不會自動清），指令會自行處理檔案鎖定，所以不另外列使用中程式。
$where = { param($q, $def) if ($q) { $q } else { $def } }
$viaCmd = { param($q, $cmd)
    if ($q) { Msg "（依 $cmd）" " (from $cmd)" }
    elseif (@($script:PccToolQuerySkipped | Where-Object { $_.Name -eq ($cmd -split ' ')[0] }).Count) { Msg '（預設位置；查詢指令沒有執行）' ' (default location; query not run)' }
    else { Msg '（預設位置）' ' (default location)' }
}
$q = Get-PccToolQuery $queries.npm
Add-Target 'npm-cache' ((Msg 'npm 快取' 'npm cache') + (& $viaCmd $q 'npm config get cache')) (& $where $q "$L\npm-cache") 'A' 'npm cache clean --force'
$q = Get-PccToolQuery $queries.pip
Add-Target 'pip-cache' ((Msg 'pip 快取' 'pip cache') + (& $viaCmd $q 'pip cache dir')) (& $where $q "$L\pip\Cache") 'A' 'pip cache purge'
$q = Get-PccToolQuery $queries.uv
Add-Target 'uv-cache' ((Msg 'uv 快取' 'uv cache') + (& $viaCmd $q 'uv cache dir')) (& $where $q "$L\uv\cache") 'A' 'uv cache clean'
$q = Get-PccToolQuery $queries.pnpm
Add-Target 'pnpm-store' ((Msg 'pnpm store' 'pnpm store') + (& $viaCmd $q 'pnpm store path')) (& $where $q "$L\pnpm\store") 'A' (Msg 'pnpm store prune（只移除沒有專案在用的套件）' 'pnpm store prune (removes only packages no project references)')
$q = Get-PccToolQuery $queries.yarn
Add-Target 'yarn-cache' ((Msg 'Yarn 快取' 'Yarn cache') + (& $viaCmd $q 'yarn cache dir')) (& $where $q "$L\Yarn\Cache") 'A' 'yarn cache clean'
$q = Get-PccToolQuery $queries.gocache
Add-Target 'go-build-cache' ((Msg 'Go 建置快取' 'Go build cache') + (& $viaCmd $q 'go env GOCACHE')) (& $where $q "$L\go-build") 'A' (Msg 'go clean -cache（官方指令）' 'go clean -cache (official command)') @('go')
$q = Get-PccToolQuery $queries.gomod
Add-Target 'go-mod-cache' ((Msg 'Go 模組快取' 'Go module cache') + (& $viaCmd $q 'go env GOMODCACHE')) (& $where $q "$U\go\pkg\mod") 'A' (Msg 'go clean -modcache（官方指令；檔案是唯讀的，不要直接刪）。之後建置會重新下載' 'go clean -modcache (official command; the files are read-only, do not delete by hand). Modules are re-downloaded on the next build') @('go')
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { "$U\.cargo" }
Add-Target 'cargo-registry' (Msg 'Cargo 套件快取（registry）' 'Cargo registry cache') (Join-Path $cargoHome 'registry') 'A' `
    (Msg 'Cargo 1.88 起會自動清掉 3 個月沒用的下載。要立即清理：關閉 cargo／rustc 後手動刪除 registry 底下的 cache 與 src（不要刪 bin），之後建置會重新下載，離線時無法建置' 'Since Cargo 1.88, downloads unused for 3 months are removed automatically. To clean now: close cargo/rustc, then delete cache and src under registry by hand (not bin); the next build re-downloads them and offline builds will fail') @('cargo', 'rustc')
Add-Target 'maven-repo' (Msg 'Maven 本機套件庫' 'Maven local repository') "$U\.m2\repository" 'B' `
    (Msg '在專案中執行 mvn dependency:purge-local-repository（只清該專案的相依）。整個刪除時，用 mvn install 安裝到本機、遠端沒有的套件會消失' 'Run mvn dependency:purge-local-repository in a project (clears only that project''s dependencies). Deleting the whole folder also loses artifacts installed locally with mvn install that exist nowhere else') @('java')
Add-Target 'nuget-cache' (Msg 'NuGet 套件快取' 'NuGet package cache') "$U\.nuget\packages" 'B' 'dotnet nuget locals all --clear'
Add-Target 'gradle-cache' (Msg 'Gradle 快取' 'Gradle cache') "$U\.gradle\caches" 'B' (Msg '停止 Gradle daemon 後刪除' 'Stop the Gradle daemon, then delete') @('java')
Add-Target 'claude-temp' (Msg 'Claude Code 工作暫存（Temp\claude）' 'Claude Code working temp (Temp\claude)') (Join-Path $env:TEMP 'claude') 'B' (Msg '只能清已結束 session 的子資料夾；正在執行的 session 一定要保留' 'Only remove subfolders of finished sessions; always keep running sessions')
Add-Target 'downloads' (Msg '下載資料夾' 'Downloads folder') "$U\Downloads" 'B' (Msg '用 organize-plan.ps1 產生預覽，確認後再整理' 'Preview with organize-plan.ps1; organize only after confirmation')

$cut = (Get-Date).AddDays(-$OlderThanDays)
$seen = @{}
$tempReal = Resolve-PccRealPath $env:TEMP
$tempBuckets = @()
$items = foreach ($c in $catalog) {
    if (-not $c.path -or -not (Test-Path -LiteralPath $c.path)) { continue }
    $real = Resolve-PccRealPath $c.path
    # 同一個實際位置只列一次（例如 npm 快取被設定到預設位置以外，又剛好和其他項目重疊）
    if ($seen.ContainsKey($real.ToLowerInvariant())) { continue }
    $seen[$real.ToLowerInvariant()] = $true
    # 快速走訪（與 scan-large-items 同一套）：不跟隨子層 junction；只在雲端的檔案不計入大小。
    # Temp 順便拆出各子項目大小，下面的「Temp 前 10 大」不用再走一次
    $isTemp = ($real -eq $tempReal)
    $s = Invoke-PccWalk -Root $real -OlderThan $cut -Breakdown $(if ($isTemp) { @($real) } else { @() })
    if ($isTemp) { $tempBuckets = @($s.Buckets) }
    if ($s.Bytes -lt 1MB) { continue }
    [pscustomobject]@{
        Id = $c.id; Name = $c.name; Path = $c.path; RealPath = $real
        Drive = ($real.Substring(0, 2)).ToUpper()
        IsLink = ($real -ne (Get-Item -LiteralPath $c.path -Force).FullName)
        Bytes = $s.Bytes; Files = $s.Files; OldBytes = $s.OldBytes
        Risk = $c.risk; Method = $c.method
        # 給桌面版判斷可以自動處理的方式：clean-old-files、clear-folder，其餘只能手動（例如官方清理指令）
        Action = if ($c.id -eq 'user-temp') { 'clean-old-files' } elseif ($c.risk -eq 'A' -and $c.method -match 'clear-folder') { 'clear-folder' } else { 'manual' }
        Procs = @($c.procs)
        RunningApps = @(Get-PccRunningProcesses $c.procs)
    }
}

# 使用者資料夾底下的 junction（例如把 anaconda3 移到 D 槽後留下的連結）
$links = @(Get-ChildItem -LiteralPath $U -Force -ErrorAction SilentlyContinue | Where-Object { (Test-PccReparsePoint $_) -and $_.PSObject.Properties['Target'] -and $_.Target } | ForEach-Object {
    [pscustomobject]@{ Path = $_.FullName; Target = (@($_.Target)[0]); LinkType = "$($_.LinkType)" }
})

# Temp 前 10 大子項目：資料夾用上面走訪時拆出的大小，直接放在 Temp 的檔案逐一列出
if (-not $tempBuckets.Count -and $tempReal) { $tempBuckets = @((Invoke-PccWalk -Root $tempReal -Breakdown @($tempReal)).Buckets) }
$tempDirBytes = @{}; foreach ($b in $tempBuckets) { if (-not $b.LooseFiles) { $tempDirBytes[$b.Path.ToLowerInvariant()] = [int64]$b.Bytes } }
$tempTop = @(Get-ChildItem -LiteralPath $env:TEMP -Force -ErrorAction SilentlyContinue | ForEach-Object {
    $b = if ($_.PSIsContainer) { $k = (Join-Path $tempReal $_.Name).ToLowerInvariant(); if ($tempDirBytes.ContainsKey($k)) { $tempDirBytes[$k] } else { 0 } } else { $_.Length }
    [pscustomobject]@{ Name = $_.Name; Bytes = [int64]$b; LastWrite = $_.LastWriteTime.ToString('yyyy-MM-dd') }
} | Sort-Object Bytes -Descending | Select-Object -First 10)

# 資源回收筒
$rb = (New-Object -ComObject Shell.Application).Namespace(10).Items()
$recycle = [pscustomobject]@{ Count = $rb.Count; Bytes = [int64](($rb | Measure-Object -Property Size -Sum).Sum) }

# Docker（有安裝才查）。Docker 沒有啟動是正常情況，不是掃描錯誤；dockerStatus 分清楚是哪一種：
# not-installed = PATH 裡找不到；not-run = 找到了但沒有執行（見 toolQueriesSkipped）；no-result = 沒有啟動、查詢失敗或逾時；ok = 有資料
$docker = $null
# 和查快取位置的指令用同一條規則與同樣的方式執行：只執行從 PATH 裡的完整路徑項目找到的 docker，工作目錄在系統資料夾。
$dockerExe = Resolve-PccToolQuery 'docker'
$dockerStatus = if ($dockerExe) { 'no-result' } elseif (@($script:PccToolQuerySkipped | Where-Object { $_.Name -eq 'docker' }).Count) { 'not-run' } else { 'not-installed' }
if ($dockerExe) {
    $dockerRows = @(Get-PccToolQueryDockerUsage $dockerExe)
    if ($dockerRows.Count) { $docker = $dockerRows; $dockerStatus = 'ok' }
}

$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    olderThanDays = $OlderThanDays
    targets = @($items | Sort-Object Bytes -Descending)
    userProfileLinks = $links
    tempTop = $tempTop
    recycleBin = $recycle
    docker = $docker
    dockerStatus = $dockerStatus
    # 沒有執行的查詢指令：不是從 PATH 裡的完整路徑項目找到的（對應的項目改用預設位置）
    toolQueriesSkipped = $script:PccToolQuerySkipped.ToArray()
    isAdmin = (Test-PccIsAdmin)
}
Save-PccJson $result (Join-Path $SessionDir 'cleanup-targets.json')

"{0,-34} {1,4} {2,10} {3,10}  {4}" -f (Msg '項目' 'Item'), (Msg '風險' 'Risk'), (Msg '大小' 'Size'), (Msg "舊於${OlderThanDays}天" ">${OlderThanDays}d old"), (Msg '備註' 'Notes')
foreach ($i in $result.targets) {
    $note = @()
    if ($i.IsLink) { $note += (Msg "實際在 $($i.Drive)（$($i.RealPath)）" "actually on $($i.Drive) ($($i.RealPath))") }
    if ($i.RunningApps.Count) { $note += (Msg "使用中: $($i.RunningApps -join ',')" "in use: $($i.RunningApps -join ',')") }
    "{0,-34} {1,4} {2,10} {3,10}  {4}" -f $i.Name, $i.Risk, (Format-PccSize $i.Bytes), (Format-PccSize $i.OldBytes), ($note -join (Msg '；' '; '))
}
Msg "資源回收筒: $($recycle.Count) 項，$(Format-PccSize $recycle.Bytes)" "Recycle Bin: $($recycle.Count) items, $(Format-PccSize $recycle.Bytes)"
if ($links.Count) { Msg "使用者資料夾中的連結（大小會算在目標磁碟）:" "Links in the user profile (size counts toward the target drive):"; $links | ForEach-Object { "  $($_.Path) -> $($_.Target)" } }
foreach ($sk in $result.toolQueriesSkipped) { Msg "沒有執行 $($sk.Name)（$($sk.Path)）：它不是從 PATH 裡的完整路徑項目找到的，可能是目前資料夾裡的同名程式，不是你安裝的工具；對應的項目改用預設位置。請檢查 PATH 是否含「.」、相對路徑或不完整的項目。" "Did not run $($sk.Name) ($($sk.Path)): it was not found through a full-path entry of PATH, so it may be a same-named program in the current folder rather than the tool you installed; the default location is used instead. Check whether PATH contains `".`", a relative entry or an incomplete entry." }
if ($docker) { 'Docker:'; $docker | ForEach-Object { (Msg "  {0,-14} {1,10} 可回收 {2}" "  {0,-14} {1,10} reclaimable {2}") -f $_.Type, $_.Size, $_.Reclaimable } }
elseif ($dockerStatus -eq 'no-result') { Msg 'Docker: 有安裝，但查不到用量（Docker 沒有啟動，或查詢沒有回應）。不影響其他項目；要看用量請啟動 Docker 後再掃一次。' 'Docker: installed, but its usage could not be read (Docker is not running, or the query did not answer). Other items are not affected; start Docker and scan again to see its usage.' }
elseif ($dockerStatus -eq 'not-installed') { Msg 'Docker: 沒有安裝（PATH 裡找不到 docker）' 'Docker: not installed (docker was not found in PATH)' }
