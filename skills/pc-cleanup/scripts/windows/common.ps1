# 共用函式。其他腳本以 . "$PSScriptRoot\common.ps1" 載入。
# 相容 Windows PowerShell 5.1 與 PowerShell 7。

$script:PccVersion = '0.2.0'

# ---- 語言 ----
# 所有腳本都可以加 -Lang zh-TW / en。沒指定時依序看：環境變數 PCC_LANG → 工作階段 baseline.json 的 lang → 系統介面語言。
# 送資源回收筒的項目在整理紀錄中用語言無關的標記，舊版的中文標記也要能讀。
$script:PccRecycleMarker = '(RecycleBin)'
$script:PccRecycleMarkers = @('(RecycleBin)', '(資源回收筒)')
function Get-PccLang {
    param([string]$Lang, [string]$SessionDir)
    if ($Lang -in 'zh-TW', 'en') { return $Lang }
    if ($env:PCC_LANG -in 'zh-TW', 'en') { return $env:PCC_LANG }
    if ($SessionDir) {
        $bl = Join-Path $SessionDir 'baseline.json'
        if (Test-Path -LiteralPath $bl) {
            try { $l = ([System.IO.File]::ReadAllText($bl, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).lang } catch { $l = $null }
            if ($l -in 'zh-TW', 'en') { return $l }
        }
    }
    if ((Get-UICulture).Name -like 'zh*') { 'zh-TW' } else { 'en' }
}
function Msg {
    # 依目前語言回傳中文或英文訊息：Msg '中文' 'English'
    param([string]$Zh, [string]$En)
    if ($script:PccLang -eq 'en') { $En } else { $Zh }
}
function Get-PccDefaultRulesFile {
    # 沒有指定 -RulesFile 時，依語言選擇預設的整理規則（資料夾名稱不同）
    $name = if ($script:PccLang -eq 'en') { 'organize-rules.en.json' } else { 'organize-rules.default.json' }
    Join-Path $PSScriptRoot "..\..\assets\$name"
}
# 載入時決定語言（呼叫端腳本的 -Lang 與 -SessionDir 參數此時已存在）
$script:PccLang = Get-PccLang -Lang $(if (Test-Path variable:Lang) { $Lang }) -SessionDir $(if (Test-Path variable:SessionDir) { $SessionDir })

function Get-PccSessionDir {
    param([string]$SessionDir)
    if (-not $SessionDir) { throw (Msg '需要 -SessionDir。請先執行 new-session.ps1 取得工作階段資料夾。' '-SessionDir is required. Run new-session.ps1 first to create a session folder.') }
    if (-not (Test-Path -LiteralPath $SessionDir)) { New-Item -ItemType Directory -Path $SessionDir -Force | Out-Null }
    (Resolve-Path -LiteralPath $SessionDir).ProviderPath
}

function Format-PccSize {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Test-PccReparsePoint {
    param([System.IO.FileSystemInfo]$Item)
    return [bool]($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

function Resolve-PccRealPath {
    # 若路徑本身是 junction / symlink，回傳實際指向的位置；否則回傳原路徑。
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force
    if ((Test-PccReparsePoint $item) -and $item.PSObject.Properties['Target'] -and $item.Target) {
        $t = @($item.Target)[0]
        if ($t -and -not [System.IO.Path]::IsPathRooted($t)) { $t = Join-Path (Split-Path $Path -Parent) $t }
        return $t
    }
    return $item.FullName
}

function Get-PccDirStats {
    # 計算資料夾大小。不跟隨子層的 junction / symlink，避免重複計算或計到別的磁碟。
    # 根目錄本身若是 junction，會改掃描實際位置（呼叫端可用 Resolve-PccRealPath 得知真實位置）。
    param(
        [string]$Path,
        [datetime]$OlderThan = [datetime]::MaxValue
    )
    $result = [pscustomobject]@{ Bytes = [int64]0; Files = 0; OldBytes = [int64]0; OldFiles = 0; SkippedLinks = 0; Errors = 0 }
    $real = Resolve-PccRealPath $Path
    if (-not $real -or -not (Test-Path -LiteralPath $real -PathType Container)) { return $result }
    $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $stack.Push((New-Object System.IO.DirectoryInfo $real))
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try { $entries = $dir.GetFileSystemInfos() } catch { $result.Errors++; continue }
        foreach ($e in $entries) {
            if (Test-PccReparsePoint $e) {
                if ($e -is [System.IO.DirectoryInfo]) { $result.SkippedLinks++; continue }
            }
            if ($e -is [System.IO.DirectoryInfo]) { $stack.Push($e); continue }
            $len = ([System.IO.FileInfo]$e).Length
            $result.Bytes += $len; $result.Files++
            if ($e.LastWriteTime -lt $OlderThan) { $result.OldBytes += $len; $result.OldFiles++ }
        }
    }
    return $result
}

function Initialize-PccWalker {
    # 編譯一次快速走訪器（C#，直接呼叫 FindFirstFileExW）。PowerShell 逐項處理每個檔案太慢，掃整顆磁碟要十分鐘以上。
    # 規則與 Get-PccDirStats 一致：不跟隨 junction／符號連結（名稱代理類型的 reparse point）；
    # 雲端資料夾（OneDrive 等非名稱代理的 reparse point）照常走訪；只在雲端、本機沒有內容的檔案另外統計，不計入大小。
    if ('PccWalker' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using FT = System.Runtime.InteropServices.ComTypes.FILETIME;
public class PccBigFile { public string Path; public long Bytes; public DateTime LastWrite; }
public class PccBucket { public string Parent; public string Path; public bool LooseFiles; public long Bytes; public long Files; }
public class PccWalkResult {
    public string Root; public long Bytes; public long Files; public long Dirs; public int Errors; public int SkippedLinks;
    public long CloudOnlyBytes; public long CloudOnlyFiles; public long OldBytes; public long OldFiles; public double Seconds;
    // NewestFileTime：走訪到的檔案（不含只在雲端的檔案）中最新的修改時間（FILETIME；0 表示沒有檔案）
    public long NewestFileTime;
    public List<string> DeniedSamples = new List<string>();
    public List<PccBigFile> BigFiles = new List<PccBigFile>();
    public List<PccBucket> Buckets = new List<PccBucket>();
}
public static class PccWalker {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FindData {
        public uint Attr; public FT Created; public FT Accessed; public FT Written;
        public uint SizeHigh; public uint SizeLow; public uint Reserved0; public uint Reserved1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AltName;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextFileW(IntPtr h, out FindData data);
    [DllImport("kernel32.dll")]
    static extern bool FindClose(IntPtr h);
    const uint DIR = 0x10, REPARSE = 0x400, OFFLINE = 0x1000, RECALL_ON_DATA = 0x400000, NAME_SURROGATE = 0x20000000;

    static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    static string Show(string p) { return p.EndsWith(":") ? p + @"\" : p; }
    static int[] Add(int[] a, int v) { int[] b = new int[a.Length + 1]; a.CopyTo(b, 0); b[a.Length] = v; return b; }
    static string Trim(string p) { string t = p.TrimEnd('\\'); return t.Length == 0 ? p : t; }
    // NTFS 允許超出 .NET DateTime 範圍的檔案時間（例如 0x7FFF000000000000）；轉換失敗時回傳 MinValue，不讓背景執行緒丟例外
    static readonly long MaxFileTime = DateTime.MaxValue.ToFileTimeUtc();
    static DateTime SafeFileTime(long wt) {
        if (wt < 0 || wt > MaxFileTime) return DateTime.MinValue;
        try { return DateTime.FromFileTime(wt); } catch (ArgumentOutOfRangeException) { return DateTime.MinValue; }
    }

    // root：要走訪的資料夾。minBig：大於等於這個大小的檔案列入 BigFiles（0 表示不收集）。
    // breakdown：要拆出「子資料夾各多大」的上層資料夾（完整路徑）。skip：完全不進入的資料夾（完整路徑）。
    // threads：同時列舉的資料夾數。SSD 上多執行緒能明顯縮短時間；傳統硬碟可傳 1。
    public static PccWalkResult Walk(string root, long minBig, string[] breakdown, string[] skip) {
        return Walk(root, minBig, breakdown, skip, Math.Min(8, Environment.ProcessorCount));
    }
    public static PccWalkResult Walk(string root, long minBig, string[] breakdown, string[] skip, int threads) {
        return Walk(root, minBig, breakdown, skip, threads, DateTime.MinValue);
    }
    // olderThan：最後修改時間早於這個時間的檔案另外計入 OldBytes／OldFiles（DateTime.MinValue 表示不統計）
    public static PccWalkResult Walk(string root, long minBig, string[] breakdown, string[] skip, int threads, DateTime olderThan) {
        DateTime t0 = DateTime.UtcNow;
        PccWalkResult res = new PccWalkResult(); res.Root = root;
        HashSet<string> bp = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (breakdown != null) foreach (string b in breakdown) if (!String.IsNullOrEmpty(b)) bp.Add(Trim(b));
        HashSet<string> sk = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (skip != null) foreach (string s in skip) if (!String.IsNullOrEmpty(s)) sk.Add(Trim(s));
        Walker w = new Walker(res, minBig, bp, sk, olderThan == DateTime.MinValue ? long.MinValue : olderThan.ToFileTime());
        w.Work.Push(new KeyValuePair<string, int[]>(Trim(root), new int[0]));
        w.Pending = 1;
        int n = Math.Max(1, Math.Min(threads, 32));
        if (n == 1) { w.Run(); }
        else {
            System.Threading.Thread[] ts = new System.Threading.Thread[n];
            for (int i = 0; i < n; i++) { ts[i] = new System.Threading.Thread(w.Run, 256 * 1024); ts[i].IsBackground = true; ts[i].Start(); }
            for (int i = 0; i < n; i++) ts[i].Join();
        }
        res.Seconds = (DateTime.UtcNow - t0).TotalSeconds;
        return res;
    }

    class Walker {
        public readonly Stack<KeyValuePair<string, int[]>> Work = new Stack<KeyValuePair<string, int[]>>();
        public int Pending;
        readonly object gate = new object();
        readonly PccWalkResult res; readonly long minBig; readonly HashSet<string> bp; readonly HashSet<string> sk; readonly long oldCut;
        public Walker(PccWalkResult r, long m, HashSet<string> b, HashSet<string> s, long cut) { res = r; minBig = m; bp = b; sk = s; oldCut = cut; }

        int NewBucket(string parent, string path, bool loose) {
            PccBucket nb = new PccBucket(); nb.Parent = Show(parent); nb.Path = path; nb.LooseFiles = loose;
            lock (res.Buckets) { res.Buckets.Add(nb); return res.Buckets.Count - 1; }
        }
        PccBucket Bucket(int i) { lock (res.Buckets) { return res.Buckets[i]; } }

        public void Run() {
            long bytes = 0, files = 0, dirs = 0, cloudB = 0, cloudF = 0, oldB = 0, oldF = 0, newest = 0; int errors = 0, links = 0;
            List<KeyValuePair<string, int[]>> kids = new List<KeyValuePair<string, int[]>>();
            while (true) {
                KeyValuePair<string, int[]> cur;
                lock (gate) {
                    while (Work.Count == 0 && Pending > 0) System.Threading.Monitor.Wait(gate);
                    if (Work.Count == 0) break;
                    cur = Work.Pop();
                }
                kids.Clear();
                // 處理單一資料夾時的任何例外都只計入錯誤，不能讓執行緒結束：否則 Pending 不會遞減，其他執行緒會永遠等待
                try {
                string dir = cur.Key; int[] bk = cur.Value;
                bool isParent = bp.Contains(dir);
                long dirBytes = 0, dirFiles = 0;
                FindData d;
                IntPtr h = FindFirstFileExW(Long(dir + @"\*"), 1, out d, 0, IntPtr.Zero, 2);
                if (h == new IntPtr(-1)) {
                    int err = Marshal.GetLastWin32Error();
                    if (err != 2 && err != 18) { errors++; lock (res.DeniedSamples) { if (res.DeniedSamples.Count < 20) res.DeniedSamples.Add(Show(dir)); } }
                } else {
                    dirs++;
                    try {
                        do {
                            string name = d.Name;
                            if (name == "." || name == "..") continue;
                            uint a = d.Attr;
                            string full = dir + @"\" + name;
                            if ((a & DIR) != 0) {
                                if ((a & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0) { links++; continue; }
                                if (sk.Contains(full)) continue;
                                kids.Add(new KeyValuePair<string, int[]>(full, isParent ? Add(bk, NewBucket(dir, full, false)) : bk));
                                continue;
                            }
                            long len = ((long)d.SizeHigh << 32) | d.SizeLow;
                            if ((a & (OFFLINE | RECALL_ON_DATA)) != 0) { cloudB += len; cloudF++; continue; }
                            dirBytes += len; dirFiles++;
                            long wt = ((long)(uint)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime;
                            if (wt < oldCut) { oldB += len; oldF++; }
                            if (wt > newest && wt <= MaxFileTime) newest = wt;
                            if (minBig > 0 && len >= minBig) {
                                PccBigFile f = new PccBigFile(); f.Path = full; f.Bytes = len;
                                f.LastWrite = SafeFileTime(wt);
                                lock (res.BigFiles) res.BigFiles.Add(f);
                            }
                        } while (FindNextFileW(h, out d));
                    } finally { FindClose(h); }
                    bytes += dirBytes; files += dirFiles;
                    if (isParent && dirFiles > 0) { bk = Add(bk, NewBucket(dir, Show(dir), true)); }
                    if (dirFiles > 0) for (int i = 0; i < bk.Length; i++) {
                        PccBucket x = Bucket(bk[i]);
                        System.Threading.Interlocked.Add(ref x.Bytes, dirBytes); System.Threading.Interlocked.Add(ref x.Files, dirFiles);
                    }
                }
                } catch (Exception) { errors++; }
                lock (gate) {
                    foreach (KeyValuePair<string, int[]> k in kids) Work.Push(k);
                    Pending += kids.Count - 1;
                    if (kids.Count > 0 || Pending == 0) System.Threading.Monitor.PulseAll(gate);
                }
            }
            lock (res) {
                res.Bytes += bytes; res.Files += files; res.Dirs += dirs; res.Errors += errors; res.SkippedLinks += links;
                res.CloudOnlyBytes += cloudB; res.CloudOnlyFiles += cloudF; res.OldBytes += oldB; res.OldFiles += oldF;
                if (newest > res.NewestFileTime) res.NewestFileTime = newest;
            }
        }
    }
}
'@
}

function Invoke-PccWalk {
    # 單次走訪：同時算出總大小、大型檔案與指定上層資料夾底下各子資料夾的大小。
    # OlderThan：另外統計最後修改時間早於這個時間的檔案（OldBytes／OldFiles）
    param([string]$Root, [int64]$MinBigBytes = 0, [string[]]$Breakdown = @(), [string[]]$Skip = @(), [int]$Threads = [math]::Min(8, [Environment]::ProcessorCount), [datetime]$OlderThan = [datetime]::MinValue)
    Initialize-PccWalker
    [PccWalker]::Walk($Root, $MinBigBytes, [string[]]@($Breakdown), [string[]]@($Skip), $Threads, $OlderThan)
}

function Get-PccDriveSnapshot {
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
        [pscustomobject]@{ Drive = $_.DeviceID; Label = $_.VolumeName; SizeBytes = [int64]$_.Size; FreeBytes = [int64]$_.FreeSpace }
    }
}

function Get-PccRunningProcesses {
    param([string[]]$Names)
    if (-not $Names) { return @() }
    @(Get-Process -Name $Names -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
}

function Get-PccFileSha256 {
    # 檔案的 SHA256（大寫十六進位，和 Get-FileHash 的 Hash 欄位格式相同），用來取代 Get-FileHash：
    # Windows PowerShell 5.1 繼承到 PowerShell 7 的 PSModulePath 時會載入 PS 7 的 Microsoft.PowerShell.Utility，Get-FileHash 就變成找不到。
    # 讀不到檔案時和 Get-FileHash 一樣寫出一筆不中斷的錯誤、不回傳值；加 -ErrorAction Stop 則丟出例外。
    # -Share：開檔時允許其他程式做什麼。預設 Read 和 Get-FileHash 相同：其他程式以寫入模式開著的檔案算讀不到，
    #   整理檔案（organize-*.ps1）靠這一點避免移走還在寫入的檔案。只是列出雜湊的報告才用 ReadWrite（例如正在寫入的紀錄檔）。
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$LiteralPath, [System.IO.FileShare]$Share = [System.IO.FileShare]::Read)
    $stream = $null; $sha = $null
    try {
        $full = $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LiteralPath)
        $stream = New-Object System.IO.FileStream($full, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $Share)
        # 5.1 的 SHA256Managed 在開啟 FIPS 原則的電腦上不能用，優先用系統提供的實作（和 Get-FileHash 相同）
        $csp = 'System.Security.Cryptography.SHA256CryptoServiceProvider' -as [type]
        $sha = if ($csp) { $csp::new() } else { [System.Security.Cryptography.SHA256]::Create() }
        $hash = [System.BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '')
    } catch {
        $ex = $_.Exception; while ($ex.InnerException) { $ex = $ex.InnerException }
        $msg = Msg "讀不到檔案 $LiteralPath：$($ex.Message)" "Cannot read file ${LiteralPath}: $($ex.Message)"
        $PSCmdlet.WriteError((New-Object System.Management.Automation.ErrorRecord((New-Object System.IO.IOException($msg, $ex)), 'PccFileReadError', [System.Management.Automation.ErrorCategory]::ReadError, $LiteralPath)))
        return
    } finally { if ($sha) { $sha.Dispose() }; if ($stream) { $stream.Dispose() } }
    $hash
}

function Save-PccJson {
    param($Object, [string]$Path)
    $json = $Object | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding $false))
}

function Read-PccJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
}

function Write-PccAction {
    # 把一筆動作寫進 actions.jsonl，作為 HTML 報告與溯源的依據。
    param(
        [Parameter(Mandatory)][string]$SessionDir,
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Action,
        [string]$Target = '',
        [string]$Command = '',
        [int64]$BytesFreed = 0,
        [ValidateSet('done', 'partial', 'skipped', 'failed', 'pending')][string]$Result = 'done',
        [ValidateSet('yes', 'recycle-bin', 'undo-script', 'reinstall', 'no')][string]$Reversible = 'no',
        [string]$UndoHint = '',
        [string]$Evidence = '',
        [string]$Note = ''
    )
    $entry = [ordered]@{
        time       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
        category   = $Category
        action     = $Action
        target     = $Target
        command    = $Command
        bytesFreed = $BytesFreed
        result     = $Result
        reversible = $Reversible
        undoHint   = $UndoHint
        evidence   = $Evidence
        note       = $Note
        user       = $env:USERNAME
        host       = $env:COMPUTERNAME
    }
    $line = ($entry | ConvertTo-Json -Compress -Depth 4)
    $file = Join-Path $SessionDir 'actions.jsonl'
    [System.IO.File]::AppendAllText($file, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding $false))
}

function Read-PccActions {
    param([string]$SessionDir)
    $file = Join-Path $SessionDir 'actions.jsonl'
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    @([System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Get-PccFinalPath {
    # 用 Windows API 取得路徑的最終實際位置：路徑中任何一層的 junction、symlink、8.3 短檔名都會被解析。
    # -VolumeGuid 時回傳 \\?\Volume{GUID}\... 形式（可分辨掛載到資料夾的磁碟區）。
    # 解析失敗（不存在、無法存取、網路位置不支援 GUID 形式）回傳 $null，呼叫端應視為「無法確認」而拒絕。
    param([string]$Path, [switch]$VolumeGuid)
    if (-not ('PccNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class PccNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandleW(IntPtr handle, StringBuilder buffer, uint length, uint flags);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    public static string GetFinalPath(string path, uint flags) {
        // 存取權 0 + FILE_FLAG_BACKUP_SEMANTICS：可以開啟資料夾，也不需要讀取權限
        IntPtr h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (h == new IntPtr(-1)) return null;
        try {
            StringBuilder sb = new StringBuilder(32768);
            uint n = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, flags);
            if (n == 0 || n >= sb.Capacity) return null;
            return sb.ToString();
        } finally { CloseHandle(h); }
    }
}
'@
    }
    $r = [PccNative]::GetFinalPath($Path, $(if ($VolumeGuid) { 1 } else { 0 }))
    if (-not $r) { return $null }
    if ($VolumeGuid) { return $r }
    if ($r -like '\\?\UNC\*') { $r = '\\' + $r.Substring(8) } elseif ($r -like '\\?\*') { $r = $r.Substring(4) }
    # 本機的系統管理共用（\\localhost\C$、\\電腦名稱\C$）視為本機路徑
    if ($r -match '^\\\\([^\\]+)\\([A-Za-z])\$(\\.*)?$' -and @('localhost', '127.0.0.1', '::1', '[::1]', $env:COMPUTERNAME) -contains $Matches[1]) { $r = $Matches[2] + ':' + $(if ($Matches[3]) { $Matches[3] } else { '\' }) }
    $r.TrimEnd('\')
}

# ---- 危險位置判斷（整理與刪除腳本共用） ----
# 判斷時用 Get-PccFinalPath 取得最終實際位置（解析路徑中任何一層的 junction、symlink、8.3 短檔名），
# 例如 C:\Documents and Settings\<user>\AppData、C:\Users\All Users、C:\PROGRA~1 都會被還原成真正的位置。
# 解析不出實際位置時一律拒絕（fail-closed）。
function Test-PccUnder([string]$Child, [string]$Parent) {
    # Child 等於 Parent 或在它底下（比對完整的路徑段，C:\ab 不算在 C:\a 底下）
    if (-not $Child -or -not $Parent) { return $false }
    ($Child.TrimEnd('\') + '\').StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}
function Get-PccResolved([string]$Path) { $f = Get-PccFinalPath $Path; if ($f) { $f } else { $Path.TrimEnd('\') } }

function Get-PccKnownUserFolders {
    # 使用者的個人資料夾：桌面、文件、圖片、影片、音樂、我的最愛、下載、OneDrive（含被重新導向到其他位置的情況）
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($n in 'Desktop', 'MyDocuments', 'MyPictures', 'MyVideos', 'MyMusic', 'Favorites') {
        $f = [Environment]::GetFolderPath($n); if ($f) { $list.Add($f) }
    }
    $dlKey = '{374DE290-123F-4565-9164-39C4925E467B}'
    $dl = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders' -Name $dlKey -ErrorAction SilentlyContinue).$dlKey
    if ($dl) { $list.Add($dl) }
    if ($env:USERPROFILE) { $list.Add((Join-Path $env:USERPROFILE 'Downloads')) }
    foreach ($v in $env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial) { if ($v) { $list.Add($v) } }
    @($list | Select-Object -Unique)
}

function Get-PccUnsafeReason {
    # 回傳「這個位置不適合做這件事」的原因；可以做時回傳 $null。P 是已展開的完整路徑。
    # Purpose：Organize（整理，會整批搬走子資料夾）、Delete（永久刪除）、Recycle（送資源回收筒）。
    # 三者共同擋下：磁碟或網路分享根目錄、使用者資料夾本身或它的上層、Windows、Program Files、ProgramData、
    # 預設使用者設定檔、.ssh／.gnupg、工作階段紀錄資料夾 PCCleanup。
    # Organize：AppData 一律拒絕，只允許 Temp「底下」的子資料夾。
    # Delete／Recycle：Windows 底下只允許 Temp 與 SoftwareDistribution\Download；AppData 與 Local、Roaming、LocalLow 不能整層清，
    # 只能清底下某個程式的資料夾。Delete 另外擋下使用者的個人資料夾（文件、桌面、下載等），因為裡面是無法重建的資料。
    param([string]$P, [ValidateSet('Organize', 'Delete', 'Recycle')][string]$Purpose = 'Organize')
    # 注意：PowerShell 的 -and / -or 優先順序相同，要加括號
    if (($P -match '^[A-Za-z]:\\?$') -or ($P.StartsWith('\\') -and $P.TrimStart('\').Split('\').Count -le 2)) { return (Msg '磁碟或網路分享的根目錄' 'the root of a drive or network share') }
    $profileDir = Get-PccResolved $env:USERPROFILE
    if (Test-PccUnder $profileDir $P) { return (Msg '使用者資料夾本身或它的上層' 'the user profile itself or one of its parents') }
    $usersDir = Split-Path $profileDir -Parent
    $sysRoot = Get-PccResolved $env:SystemRoot
    if ($sysRoot -and (Test-PccUnder $P $sysRoot)) {
        $allowed = $false
        if ($Purpose -ne 'Organize') { foreach ($sub in 'Temp', 'SoftwareDistribution\Download') { if (Test-PccUnder $P (Join-Path $sysRoot $sub)) { $allowed = $true } } }
        if (-not $allowed) { return (Msg "系統、程式或帳號設定資料夾（$env:SystemRoot）" "a system, program or account settings folder ($env:SystemRoot)") }
    }
    $protected = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData,
        (Join-Path $usersDir 'Default'), (Join-Path $profileDir '.ssh'), (Join-Path $profileDir '.gnupg'))
    foreach ($s in $protected) {
        if ($s -and (Test-PccUnder $P (Get-PccResolved $s))) { return (Msg "系統、程式或帳號設定資料夾（$s）" "a system, program or account settings folder ($s)") }
    }
    $sessions = Join-Path $profileDir 'PCCleanup'
    if (Test-PccUnder $P $sessions) { return (Msg "清理工作階段的紀錄資料夾（$sessions），裡面有還原需要的紀錄" "the cleanup session folder ($sessions), which holds the logs needed to undo changes") }
    $appData = Join-Path $profileDir 'AppData'
    if ($Purpose -eq 'Organize') {
        # AppData（含 Local、Roaming、LocalLow 與 AppData 本身）一律拒絕，只允許 Temp「底下」的子資料夾，不含 Temp 本身
        if (Test-PccUnder $P $appData) {
            foreach ($t in @((Get-PccResolved $env:TEMP), (Join-Path $appData 'Local\Temp'))) {
                if ($t -and (Test-PccUnder $P $t) -and $P.TrimEnd('\').Length -gt $t.TrimEnd('\').Length) { return $null }
            }
            return (Msg "應用程式資料夾（$appData）" "an application data folder ($appData)")
        }
        return $null
    }
    foreach ($a in @($appData, (Join-Path $appData 'Local'), (Join-Path $appData 'Roaming'), (Join-Path $appData 'LocalLow'))) {
        if ((Test-PccUnder $P $a) -and (Test-PccUnder $a $P)) { return (Msg "整個應用程式資料夾（$a），只能清理底下某個程式的資料夾" "a whole application data folder ($a); only a single program's folder inside it can be cleaned") }
    }
    if ($Purpose -eq 'Delete') {
        foreach ($k in Get-PccKnownUserFolders) {
            $kr = Get-PccResolved $k
            # 資料夾被設成使用者資料夾本身或它的上層時（設定錯誤），不拿來判斷，否則所有快取都會被擋
            if (-not $kr -or (Test-PccUnder $profileDir $kr)) { continue }
            if (Test-PccUnder $P $kr) { return (Msg "使用者的個人資料夾（$k），裡面的檔案刪了無法重建；需要清理時改用 -Recycle 送資源回收筒" "a personal folder ($k) whose files cannot be rebuilt; use -Recycle to send them to the Recycle Bin instead") }
        }
    }
    return $null
}

function Get-PccTargetUnsafeReason {
    # 同時檢查路徑字面與最終實際位置（例如指向文件資料夾的 junction 也會被擋下）；解析不出實際位置時拒絕。
    param([string]$Path, [ValidateSet('Organize', 'Delete', 'Recycle')][string]$Purpose = 'Organize')
    $final = Get-PccFinalPath $Path
    if (-not $final) { return (Msg '無法解析實際位置' 'its real location cannot be resolved') }
    foreach ($cp in @($Path.TrimEnd('\'), $final) | Where-Object { $_ } | Select-Object -Unique) {
        $r = Get-PccUnsafeReason $cp $Purpose
        if ($r) { return $r }
    }
    return $null
}

$script:PccBinInfo = @{}
function Get-PccRecycleBinBlocker {
    # 回傳「這個項目無法進資源回收筒」的原因；可以進資源回收筒時回傳 $null。
    # Windows 遇到下列情況會不經詢問直接永久刪除，所以要事先擋下來：
    # 網路或卸除式磁碟、群組原則停用資源回收筒、該磁碟設定為「不要移到資源回收筒」、項目大於資源回收筒上限。
    # 判斷依據是項目「實際所在」的磁碟區（經過 junction、掛載點後的位置），不是路徑字面上的磁碟代號。
    # 無法確認時一律拒絕。資源回收筒只是已滿（但放得下）時，Windows 會清掉最舊的項目，不會永久刪除這個項目。
    param([string]$Path, [int64]$Bytes)
    if ($Path -like '\\?\UNC\*' -or ($Path.StartsWith('\\') -and -not $Path.StartsWith('\\?\'))) { return (Msg '網路路徑沒有資源回收筒' 'network paths have no Recycle Bin') }
    # 路徑字面上的磁碟代號必須是真正的磁碟區（subst 虛擬磁碟沒有自己的資源回收筒）
    if ($null -eq $script:PccVols) { $script:PccVols = @(Get-CimInstance Win32_Volume -ErrorAction SilentlyContinue) }  # 同一次執行只查一次
    $vols = $script:PccVols
    $plain = if ($Path -like '\\?\*') { $Path.Substring(4) } else { $Path }
    if ($plain -match '^([A-Za-z]:)' -and -not ($vols | Where-Object { $_.DriveLetter -eq $Matches[1].ToUpper() })) { return (Msg "$($Matches[1]) 不是真正的磁碟區（可能是 subst 虛擬磁碟），不送資源回收筒" "$($Matches[1]) is not a real volume (possibly a subst drive); not sending to the Recycle Bin") }
    $gp = Get-PccFinalPath -Path $Path -VolumeGuid
    if (-not $gp -or $gp -notmatch '\{[0-9a-fA-F-]+\}') { return (Msg '無法確認項目實際所在的磁碟區（可能是網路位置或無法存取），不送資源回收筒' 'cannot determine which volume the item is actually on (network location or inaccessible); not sending to the Recycle Bin') }
    $guid = $Matches[0].ToLower()
    if (-not $script:PccBinInfo.ContainsKey($guid)) {
        $info = @{ Blocker = $null; Cap = [int64]0; Name = $guid }
        $vol = $vols | Where-Object { $_.DeviceID -and $_.DeviceID.ToLower().Contains($guid) } | Select-Object -First 1
        if (-not $vol) { $info.Blocker = (Msg "找不到磁碟區 $guid 的資訊，無法確認資源回收筒設定" "no information for volume $guid; cannot verify Recycle Bin settings") }
        else {
            $info.Name = if ($vol.DriveLetter) { $vol.DriveLetter } else { $vol.Name }
            if ($vol.DriveType -ne 3) { $info.Blocker = (Msg "$($info.Name) 不是本機固定磁碟，可能沒有資源回收筒" "$($info.Name) is not a local fixed disk and may have no Recycle Bin") }
            foreach ($k in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer') {
                if ((Get-ItemProperty -LiteralPath $k -Name NoRecycleFiles -ErrorAction SilentlyContinue).NoRecycleFiles -eq 1) { $info.Blocker = (Msg '群組原則停用了資源回收筒' 'the Recycle Bin is disabled by Group Policy') }
            }
            if (-not $info.Blocker) {
                $p = Get-ItemProperty -LiteralPath "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume\$guid" -ErrorAction SilentlyContinue
                if ($p -and $p.NukeOnDelete -eq 1) { $info.Blocker = (Msg "$($info.Name) 的資源回收筒設定為「不要將檔案移到資源回收筒」" "$($info.Name) is set to remove files immediately instead of using the Recycle Bin") }
                elseif ($p -and $p.MaxCapacity) { $info.Cap = [int64]$p.MaxCapacity * 1MB }
                # 沒有登錄設定（從未調整過資源回收筒）時，用保守的估計：磁碟區容量的 5%
                if (-not $info.Blocker -and -not $info.Cap) { $info.Cap = [int64]([double]$vol.Capacity * 0.05) }
            }
        }
        $script:PccBinInfo[$guid] = $info
    }
    $i = $script:PccBinInfo[$guid]
    if ($i.Blocker) { return $i.Blocker }
    if ($Bytes -gt $i.Cap) { return (Msg "大小 $(Format-PccSize $Bytes) 超過 $($i.Name) 資源回收筒上限 $(Format-PccSize $i.Cap)" "size $(Format-PccSize $Bytes) exceeds the $($i.Name) Recycle Bin limit of $(Format-PccSize $i.Cap)") }
    return $null
}

function Remove-PccToRecycleBin {
    # 送資源回收筒。無法確定能進資源回收筒時丟出例外、不刪除，避免被 Windows 直接永久刪除。
    param([string]$Path, [int64]$Bytes = -1)
    if ($Bytes -lt 0) {
        $item = Get-Item -LiteralPath $Path -Force
        $Bytes = if ($item.PSIsContainer) { (Get-PccDirStats $item.FullName).Bytes } else { $item.Length }
    }
    $blocker = Get-PccRecycleBinBlocker -Path $Path -Bytes $Bytes
    if ($blocker) { throw (Msg "無法送資源回收筒（為避免被直接永久刪除，已保留原檔）：$blocker" "Cannot send to the Recycle Bin (original kept to avoid permanent deletion): $blocker") }
    Add-Type -AssemblyName Microsoft.VisualBasic
    $ui = [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs
    $rc = [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin
    if (Test-Path -LiteralPath $Path -PathType Container) {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($Path, $ui, $rc)
    } else {
        [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($Path, $ui, $rc)
    }
}

function Get-PccFreePath {
    # 目的地已有同名項目時自動加上 (2)、(3)… 避免覆蓋。
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $Path }
    $dir = Split-Path $Path -Parent
    $name = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    $i = 2
    while (Test-Path -LiteralPath (Join-Path $dir "$name ($i)$ext")) { $i++ }
    Join-Path $dir "$name ($i)$ext"
}

function Test-PccIsAdmin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Remove-PccTree {
    # 刪除一個檔案或資料夾（資料夾連同內容），但不跟進 junction／符號連結：遇到連結只刪除連結本身，不碰它指向的內容。
    # Windows PowerShell 5.1 的 Remove-Item -Recurse 遇到資料夾連結時會跟進去，把目標（可能在別顆磁碟）的內容一起刪掉，所以不用它。
    # 唯讀屬性會先清掉再刪（快取裡常見，例如 git 物件）。有項目刪不掉時，先刪完其他能刪的，最後再丟出例外。
    param([Parameter(Mandatory)][string]$Path)
    $ro = [System.IO.FileAttributes]::ReadOnly
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (Test-PccReparsePoint $item) {
        if ($item.PSIsContainer) { [System.IO.Directory]::Delete($item.FullName, $false) } else { [System.IO.File]::Delete($item.FullName) }
        return
    }
    if (-not $item.PSIsContainer) {
        if ($item.Attributes -band $ro) { $item.Attributes = $item.Attributes -band (-bnot $ro) }
        [System.IO.File]::Delete($item.FullName); return
    }
    $errors = 0; $firstError = $null
    $dirs = New-Object System.Collections.Generic.List[System.IO.DirectoryInfo]
    $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
    $stack.Push([System.IO.DirectoryInfo]$item)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop(); $dirs.Add($dir)
        try { $entries = $dir.GetFileSystemInfos() } catch { $errors++; if (-not $firstError) { $firstError = $_.Exception.Message }; continue }
        foreach ($e in $entries) {
            try {
                if (Test-PccReparsePoint $e) {
                    # 連結：只刪除連結本身（RemoveDirectory／DeleteFile 都不會碰到目標）
                    if ($e -is [System.IO.DirectoryInfo]) { [System.IO.Directory]::Delete($e.FullName, $false) } else { [System.IO.File]::Delete($e.FullName) }
                } elseif ($e -is [System.IO.DirectoryInfo]) {
                    $stack.Push($e)
                } else {
                    if ($e.Attributes -band $ro) { $e.Attributes = $e.Attributes -band (-bnot $ro) }
                    [System.IO.File]::Delete($e.FullName)
                }
            } catch { $errors++; if (-not $firstError) { $firstError = $_.Exception.Message } }
        }
    }
    # 子資料夾一定排在它的上層之後，反過來刪就會先刪最深的
    for ($i = $dirs.Count - 1; $i -ge 0; $i--) {
        $d = $dirs[$i]
        try {
            if ($d.Attributes -band $ro) { $d.Attributes = $d.Attributes -band (-bnot $ro) }
            [System.IO.Directory]::Delete($d.FullName, $false)
        } catch { $errors++; if (-not $firstError) { $firstError = $_.Exception.Message } }
    }
    if ($errors) { throw (Msg "有 $errors 個項目無法刪除（被占用或沒有權限）：$firstError" "$errors items could not be deleted (in use or access denied): $firstError") }
}

# ---- 依名稱找資料夾（git 專案、快取資料夾的通則掃描共用） ----
function Initialize-PccFinder {
    # 廣度優先走訪，找出名稱符合的項目。規則與 PccWalker 一致：不跟隨 junction／符號連結（名稱代理類型的 reparse point）。
    # 找到的資料夾本身不再往下走（例如找到 Cache 就不進 Cache 裡面），但它的上層會繼續往下，
    # 所以 repo 裡的 .claude\worktrees\<名稱> 這類放在專案底下的 worktree 也找得到。
    if ('PccFinder' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using FT = System.Runtime.InteropServices.ComTypes.FILETIME;
public class PccFindHit { public string Path; public string Parent; public string Name; public bool IsDir; public bool IsLink; public int Depth; }
public class PccFindResult { public List<PccFindHit> Hits = new List<PccFindHit>(); public bool Truncated; public long Dirs; public int Errors; public int SkippedLinks; }
public static class PccFinder {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FindData {
        public uint Attr; public FT Created; public FT Accessed; public FT Written;
        public uint SizeHigh; public uint SizeLow; public uint Reserved0; public uint Reserved1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AltName;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstFileExW(string name, int infoLevel, out FindData data, int searchOp, IntPtr filter, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextFileW(IntPtr h, out FindData data);
    [DllImport("kernel32.dll")]
    static extern bool FindClose(IntPtr h);
    const uint DIR = 0x10, REPARSE = 0x400, NAME_SURROGATE = 0x20000000;
    static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    static string Trim(string p) { string t = p.TrimEnd('\\'); return t.Length == 0 ? p : t; }

    // root：起點。maxDepth：最多往下幾層（root 的子項目是第 1 層）。match：要找的名稱（不分大小寫）。
    // matchFiles：檔案也算（git worktree 的 .git 是檔案）。skipNames：不進入的資料夾名稱（以 * 結尾的是名稱前綴）。skipPaths：不進入的完整路徑。
    // maxDirs：最多列舉幾個資料夾，超過就停止並標記 Truncated。
    // reportLinks：名稱符合的 junction／符號連結（資料夾或檔案）也列入 Hits（IsLink = true），但不跟進、不讀內容；預設略過。
    public static PccFindResult Find(string root, int maxDepth, string[] match, bool matchFiles, string[] skipNames, string[] skipPaths, long maxDirs) {
        return Find(root, maxDepth, match, matchFiles, skipNames, skipPaths, maxDirs, false);
    }
    public static PccFindResult Find(string root, int maxDepth, string[] match, bool matchFiles, string[] skipNames, string[] skipPaths, long maxDirs, bool reportLinks) {
        PccFindResult res = new PccFindResult();
        HashSet<string> m = new HashSet<string>(match ?? new string[0], StringComparer.OrdinalIgnoreCase);
        HashSet<string> sn = new HashSet<string>(skipNames ?? new string[0], StringComparer.OrdinalIgnoreCase);
        List<string> snPrefix = new List<string>();
        foreach (string s in sn) if (s.Length > 1 && s.EndsWith("*")) snPrefix.Add(s.Substring(0, s.Length - 1));
        HashSet<string> sp = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (skipPaths != null) foreach (string s in skipPaths) if (!String.IsNullOrEmpty(s)) sp.Add(Trim(s));
        Queue<KeyValuePair<string, int>> q = new Queue<KeyValuePair<string, int>>();
        string r0 = Trim(root);
        if (r0.EndsWith(":")) r0 += @"\";
        q.Enqueue(new KeyValuePair<string, int>(r0, 0));
        while (q.Count > 0) {
            if (maxDirs > 0 && res.Dirs >= maxDirs) { res.Truncated = true; break; }
            KeyValuePair<string, int> cur = q.Dequeue();
            string dir = cur.Key; int depth = cur.Value;
            FindData d;
            IntPtr h = FindFirstFileExW(Long(dir.TrimEnd('\\') + @"\*"), 1, out d, 0, IntPtr.Zero, 2);
            if (h == new IntPtr(-1)) {
                int err = Marshal.GetLastWin32Error();
                if (err != 2 && err != 18) res.Errors++;
                continue;
            }
            res.Dirs++;
            try {
                do {
                    string name = d.Name;
                    if (name == "." || name == "..") continue;
                    bool isDir = (d.Attr & DIR) != 0;
                    string full = dir.TrimEnd('\\') + @"\" + name;
                    bool isLink = (d.Attr & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0;
                    if (reportLinks && isLink && m.Contains(name)) {
                        PccFindHit lh = new PccFindHit(); lh.Path = full; lh.Parent = dir; lh.Name = name; lh.IsDir = isDir; lh.IsLink = true; lh.Depth = depth + 1;
                        res.Hits.Add(lh);
                        continue;
                    }
                    if (isDir && isLink) { res.SkippedLinks++; continue; }
                    if (m.Contains(name) && (isDir || matchFiles)) {
                        PccFindHit hit = new PccFindHit(); hit.Path = full; hit.Parent = dir; hit.Name = name; hit.IsDir = isDir; hit.IsLink = isLink; hit.Depth = depth + 1;
                        res.Hits.Add(hit);
                        continue;
                    }
                    if (!isDir) continue;
                    if (sn.Contains(name) || sp.Contains(full)) continue;
                    bool pre = false;
                    foreach (string x in snPrefix) if (name.StartsWith(x, StringComparison.OrdinalIgnoreCase)) { pre = true; break; }
                    if (pre) continue;
                    if (depth + 1 < maxDepth) q.Enqueue(new KeyValuePair<string, int>(full, depth + 1));
                } while (FindNextFileW(h, out d));
            } catch (Exception) { res.Errors++; }
            finally { FindClose(h); }
        }
        return res;
    }
}
'@
}

function Find-PccNamedItems {
    param([string]$Root, [int]$MaxDepth = 8, [string[]]$Match, [switch]$MatchFiles, [string[]]$SkipNames = @(), [string[]]$SkipPaths = @(), [int64]$MaxDirs = 200000, [switch]$ReportLinks)
    Initialize-PccFinder
    [PccFinder]::Find($Root, $MaxDepth, [string[]]@($Match), [bool]$MatchFiles, [string[]]@($SkipNames), [string[]]@($SkipPaths), $MaxDirs, [bool]$ReportLinks)
}

# ---- 找 git 專案的預設範圍 ----
# 預設只找常見的開發資料夾，不掃整個使用者資料夾或磁碟根目錄：下載、桌面、OneDrive、暫存、AppData 這類放別人給的檔案或同步資料的地方不找，
# 這些地方的專案常常來自別人，列出來也沒有幫助。使用者可用 -Roots 自己指定其他位置。
$script:PccGitScanSkipNames = @('Downloads', 'Desktop', '桌面', '下載', 'Temp', 'OneDrive', 'OneDrive - *', 'AppData')
$script:PccGitDevFolderNames = @('source', 'repos', 'Code', 'Projects', 'dev', 'GitHub')
$script:PccGitDriveFolderNames = @('Code', 'src', 'repos', 'Projects', 'dev', 'GitHub')
function Get-PccGitScanExcludedPaths {
    # 不找 git 專案的位置（完整路徑）：下載、桌面、OneDrive、暫存資料夾、AppData
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($f in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('LocalApplicationData'), [Environment]::GetFolderPath('ApplicationData'),
            $env:TEMP, $env:TMP, $env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial)) { if ($f) { $list.Add($f.TrimEnd('\')) } }
    $dlKey = '{374DE290-123F-4565-9164-39C4925E467B}'
    $dl = (Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders' -Name $dlKey -ErrorAction SilentlyContinue).$dlKey
    if ($dl) { $list.Add($dl.TrimEnd('\')) }
    if ($env:USERPROFILE) {
        foreach ($n in 'Downloads', 'Desktop', 'AppData', 'OneDrive') { $list.Add([System.IO.Path]::Combine($env:USERPROFILE, $n)) }
        # 商用帳號的「OneDrive - 公司名」
        foreach ($d in @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -Filter 'OneDrive*' -ErrorAction SilentlyContinue)) { $list.Add($d.FullName) }
    }
    @($list | Select-Object -Unique)
}
function Get-PccGitDefaultRoots {
    # 預設要找 git 專案的資料夾：使用者資料夾底下的 source、repos、Code、Projects、dev、GitHub 與「文件\GitHub」，
    # 以及每顆磁碟根目錄的 Code、src、repos、Projects、dev、GitHub。只列出存在的資料夾；在 Excluded 底下、不在本機固定磁碟上的不列出（放在 Skipped）。
    param([string]$UserProfile = $env:USERPROFILE, [string]$Documents = [Environment]::GetFolderPath('MyDocuments'),
        [string[]]$DriveRoots = @(Get-PccDriveSnapshot | ForEach-Object { "$($_.Drive)\" }), [string[]]$Excluded = (Get-PccGitScanExcludedPaths))
    $cand = New-Object System.Collections.Generic.List[string]
    if ($UserProfile) {
        foreach ($n in $script:PccGitDevFolderNames) { $cand.Add([System.IO.Path]::Combine($UserProfile, $n)) }
        $cand.Add([System.IO.Path]::Combine($UserProfile, 'Documents', 'GitHub'))
    }
    if ($Documents) { $cand.Add([System.IO.Path]::Combine($Documents, 'GitHub')) }
    foreach ($d in $DriveRoots) { if ($d) { foreach ($n in $script:PccGitDriveFolderNames) { $cand.Add([System.IO.Path]::Combine($d, $n)) } } }
    $roots = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[object]
    foreach ($c in $cand) {
        # 先確認是本機固定磁碟上的路徑（白名單），才去開啟它
        if (Get-PccUnsafePathReason $c) { $skipped.Add([pscustomobject]@{ Path = $c; Reason = 'not-local' }); continue }
        if (-not (Test-Path -LiteralPath $c -PathType Container)) { continue }
        $real = Resolve-PccRealPath $c
        if (-not $real) { continue }
        $real = Get-PccResolved $real
        if (@($Excluded | Where-Object { $_ -and ((Test-PccUnder $real $_) -or (Test-PccUnder $c $_)) }).Count) { $skipped.Add([pscustomobject]@{ Path = $c; Reason = 'excluded' }); continue }
        if (@($roots | Where-Object { Test-PccUnder $real $_ }).Count) { continue }
        foreach ($r in @($roots | Where-Object { Test-PccUnder $_ $real })) { [void]$roots.Remove($r) }
        $roots.Add($real)
    }
    [pscustomobject]@{ Roots = $roots.ToArray(); Skipped = $skipped.ToArray() }
}

# ---- 本機路徑檢查（掃描起點用） ----
# 要掃描的位置必須在本機固定磁碟上：不是 UNC、網路磁碟機、抽取式磁碟、subst 到網路的磁碟，路徑上的 junction／符號連結也不能指到這些位置。
# 只讀屬性與連結本身記錄的目標，不跟進連結去開啟目標。
function Get-PccLinkTarget([string]$Path) {
    # 只讀連結本身記錄的目標，不跟進；不是 junction／符號連結（例如 OneDrive 的雲端檔）時回傳 $null
    try {
        $i = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $t = if ($i.PSObject.Properties['LinkTarget'] -and $i.LinkTarget) { $i.LinkTarget } elseif ($i.PSObject.Properties['Target']) { @($i.Target)[0] } else { $null }
        if (-not $t) { return $null }
        $t = "$t"
        # \\?\、\??\ 前綴：UNC 改寫成 \\主機\…（會被判為網路），磁碟路徑去掉前綴
        if ($t -match '^(?:\\\\\?\\|\\\?\?\\)UNC\\(.*)$') { return ('\\' + $Matches[1]) }
        if ($t -match '^(?:\\\\\?\\|\\\?\?\\)([A-Za-z]:\\.*)$') { return $Matches[1] }
        if ($t -match '^([A-Za-z]:|\\|/)') { return $t }
        # 前綴已經被去掉、只剩「UNC\主機\分享\…」的形式（Windows PowerShell 5.1 的 Target 可能這樣回傳）：一樣是網路位置，
        # 不能當成相對路徑接到連結所在的資料夾後面
        if ($t -match '^UNC\\(.*)$') { return ('\\' + $Matches[1]) }
        [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Path), $t)
    } catch { $null }
}
function Initialize-PccDosDevice {
    if ('PccDosDevice' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PccDosDevice {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint QueryDosDeviceW(string name, [Out] char[] buffer, int max);
    // 磁碟代號（例如 "C:"）對應的裝置；subst 會是 \??\D:\資料夾 或 \??\UNC\主機\分享
    public static string[] Query(string name) {
        char[] buf = new char[32768];
        uint n = QueryDosDeviceW(name, buf, buf.Length);
        if (n == 0) return null;
        return new string(buf, 0, (int)n).Split(new char[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
    }
}
'@
}
function Get-PccDeviceTargetProblem([string]$Letter, [string[]]$Targets, [int]$Depth = 0) {
    # 只看 QueryDosDevice 回傳的字串：必須是本機的磁碟區（\Device\HarddiskVolumeN），或 subst 到另一個也通過檢查的本機路徑（\??\D:\資料夾）。
    # 其他對應（\??\UNC\主機\分享、\Device\LanmanRedirector\…、\Device\Mup\… 等）一律不接受。沒問題回傳 $null。
    foreach ($t in $Targets) {
        if ($t -match '^\\Device\\HarddiskVolume\d+$') { continue }
        if ($t -match '^\\\?\?\\([A-Za-z]:\\.*)$' -and $Depth -lt 4) {
            $r = Get-PccUnsafePathReason $Matches[1] ($Depth + 1)
            if ($r) { return "drive ${Letter}: is substituted for $t ($r)" }
            continue
        }
        return "drive ${Letter}: maps to $t"
    }
    $null
}
function Get-PccDriveProblem([string]$Letter, [int]$Depth = 0) {
    # 磁碟必須是本機固定磁碟（DriveType Fixed），且對應到本機的磁碟區（\Device\HarddiskVolumeN），
    # 或 subst 到另一個也符合條件的本機路徑。沒問題回傳 $null。結果在同一個程序裡快取。
    $L = $Letter.ToUpperInvariant()
    if (-not $script:PccDriveCheck) { $script:PccDriveCheck = @{} }
    if ($script:PccDriveCheck.ContainsKey($L)) { return $script:PccDriveCheck[$L] }
    $why = $null
    try {
        $dt = (New-Object System.IO.DriveInfo $L).DriveType
        if ($dt -ne [System.IO.DriveType]::Fixed) { $why = "drive ${L}: is $dt, not a fixed local drive" }
    } catch { $why = "drive ${L}: could not be checked" }
    if (-not $why) {
        Initialize-PccDosDevice
        $targets = [PccDosDevice]::Query("${L}:")
        if (-not $targets) { $why = "drive ${L}: could not be queried" }
        else { $why = Get-PccDeviceTargetProblem $L $targets $Depth }
    }
    $script:PccDriveCheck[$L] = $why
    $why
}
# 只做字串正規化（處理 .、..、多餘的分隔符號），不碰檔案系統。
# GetFullPath 遇到含 ~ 的路徑會當成 8.3 短檔名、呼叫 GetLongPathName 查檔案系統（可能經 junction 或網路磁碟機連到外部主機），
# 所以先把 ~ 換成佔位字元（Get-PccUnsafePathReason 已拒絕含佔位字元的輸入），正規化後再換回來；短檔名保持原樣，由呼叫端逐段檢查。
function ConvertTo-PccLexicalFullPath([string]$Path) {
    $ph = [string][char]0xE000
    [System.IO.Path]::GetFullPath($Path.Replace('~', $ph)).Replace($ph, '~')
}
# 呼叫端傳入的路徑：相對路徑用目前資料夾補成完整路徑（Path.Combine 只做字串處理）；
# 其他形式（UNC、\\?\、//主機、\ 開頭、C:相對路徑）原樣回傳，交給 Get-PccUnsafePathReason 拒絕。不碰檔案系統。
function ConvertTo-PccArgPath([string]$Path) {
    if (-not $Path -or $Path -match '^([A-Za-z]:|[\\/])') { return $Path }
    $base = (Get-Location).ProviderPath
    if (-not $base) { return $Path }
    [System.IO.Path]::Combine($base, $Path)
}
function Get-PccUnsafePathReason([string]$Path, [int]$Depth = 0) {
    # 白名單：完整路徑必須是「X:\」開頭、所在磁碟通過 Get-PccDriveProblem，且沿途的 junction／符號連結目標也符合同樣條件。
    # 路徑尾端不存在的部分不檢查（git 開檔會在本機失敗）；其他讀不到的情況、其他種類的 reparse point 都不接受。沒問題回傳 $null。
    # 順序：先只看字串（形式與字元），再只看磁碟代號（DriveType、QueryDosDevice），都通過後才正規化路徑、逐段讀屬性，
    # 避免 UNC、網路磁碟機上的路徑在檢查前就被開啟（例如 GetFullPath 展開 8.3 短檔名時會經 SMB 連到外部主機）。
    if ($Depth -gt 8) { return 'too many nested links' }
    if (-not $Path) { return 'empty path' }
    if ($Path -notmatch '^[A-Za-z]:[\\/]') { return 'not an absolute path on a drive letter' }
    if ($Path -match '[\x00-\x1f\x7f?*"<>|\uE000]' -or $Path.IndexOf(':', 2) -ge 0) { return 'contains characters that are not allowed in a local path' }
    $dp = Get-PccDriveProblem $Path.Substring(0, 1) $Depth
    if ($dp) { return $dp }
    $full = try { ConvertTo-PccLexicalFullPath $Path } catch { return 'invalid path' }
    if ($full -notmatch '^[A-Za-z]:\\') { return 'not an absolute path on a drive letter' }
    $dp = Get-PccDriveProblem $full.Substring(0, 1) $Depth
    if ($dp) { return $dp }
    $cur = $full.Substring(0, 3)
    foreach ($part in ($full.Substring(3) -split '\\' | Where-Object { $_ })) {
        $cur = [System.IO.Path]::Combine($cur, $part)
        $attr = $null
        try { $attr = [System.IO.File]::GetAttributes($cur) }
        catch [System.IO.FileNotFoundException] { return $null }
        catch [System.IO.DirectoryNotFoundException] { return $null }
        catch { return "could not read $cur" }
        if ($attr -band [System.IO.FileAttributes]::ReparsePoint) {
            $it = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
            $lt = if ($it -and $it.PSObject.Properties['LinkType']) { "$($it.LinkType)" } else { '' }
            if ($lt -ne 'Junction' -and $lt -ne 'SymbolicLink') { return "reparse point that is not a junction or symbolic link: $cur" }
            $t = Get-PccLinkTarget $cur
            if (-not $t) { return "link target could not be read: $cur" }
            $r = Get-PccUnsafePathReason $t ($Depth + 1)
            if ($r) { return "link $cur -> ${t}: $r" }
        }
    }
    $null
}

# 專案產物：資料夾名稱 + 同層必須有的標記檔（參考 kondo 的做法）。標記檔可用萬用字元。
# 只用名稱與標記檔判斷，不問 git（不知道它是否被 .gitignore 排除），所以只列出大小供參考，不會自動刪除。
$script:PccArtifactRules = @(
    @{ name = 'node_modules'; markers = @('package.json'); kind = 'Node.js' }
    @{ name = '.next'; markers = @('package.json'); kind = 'Next.js' }
    @{ name = '.nuxt'; markers = @('package.json'); kind = 'Nuxt' }
    @{ name = '.svelte-kit'; markers = @('package.json'); kind = 'SvelteKit' }
    @{ name = '.angular'; markers = @('angular.json'); kind = 'Angular' }
    @{ name = '.parcel-cache'; markers = @('package.json'); kind = 'Parcel' }
    @{ name = '.turbo'; markers = @('package.json', 'turbo.json'); kind = 'Turborepo' }
    @{ name = 'target'; markers = @('Cargo.toml'); kind = 'Rust' }
    @{ name = 'target'; markers = @('pom.xml'); kind = 'Maven' }
    @{ name = 'build'; markers = @('build.gradle', 'build.gradle.kts', 'settings.gradle', 'settings.gradle.kts'); kind = 'Gradle' }
    @{ name = '.gradle'; markers = @('build.gradle', 'build.gradle.kts', 'settings.gradle', 'settings.gradle.kts'); kind = 'Gradle' }
    @{ name = 'bin'; markers = @('*.csproj', '*.fsproj', '*.vbproj'); kind = '.NET' }
    @{ name = 'obj'; markers = @('*.csproj', '*.fsproj', '*.vbproj'); kind = '.NET' }
    @{ name = '.venv'; markers = @('pyproject.toml', 'requirements.txt', 'setup.py', 'Pipfile'); kind = 'Python' }
    @{ name = 'venv'; markers = @('pyproject.toml', 'requirements.txt', 'setup.py', 'Pipfile'); kind = 'Python' }
    @{ name = '__pycache__'; markers = @('*.py'); kind = 'Python' }
    @{ name = '.pytest_cache'; markers = @('pyproject.toml', 'pytest.ini', 'setup.cfg', 'tox.ini', 'setup.py'); kind = 'Python' }
    @{ name = '.mypy_cache'; markers = @('pyproject.toml', 'mypy.ini', 'setup.cfg', 'setup.py'); kind = 'Python' }
    @{ name = '.tox'; markers = @('tox.ini', 'pyproject.toml'); kind = 'Python' }
    @{ name = '.dart_tool'; markers = @('pubspec.yaml'); kind = 'Dart/Flutter' }
    @{ name = 'build'; markers = @('pubspec.yaml'); kind = 'Flutter' }
    @{ name = '.zig-cache'; markers = @('build.zig'); kind = 'Zig' }
    @{ name = 'zig-out'; markers = @('build.zig'); kind = 'Zig' }
    @{ name = '_build'; markers = @('mix.exs'); kind = 'Elixir' }
    @{ name = 'deps'; markers = @('mix.exs'); kind = 'Elixir' }
    @{ name = '.stack-work'; markers = @('stack.yaml'); kind = 'Haskell' }
    @{ name = 'dist-newstyle'; markers = @('*.cabal', 'cabal.project'); kind = 'Haskell' }
    @{ name = 'vendor'; markers = @('composer.json'); kind = 'PHP' }
    @{ name = 'Library'; markers = @('ProjectSettings'); kind = 'Unity' }
    @{ name = 'Temp'; markers = @('ProjectSettings'); kind = 'Unity' }
    @{ name = 'Intermediate'; markers = @('*.uproject'); kind = 'Unreal' }
    @{ name = 'Binaries'; markers = @('*.uproject'); kind = 'Unreal' }
    @{ name = 'DerivedDataCache'; markers = @('*.uproject'); kind = 'Unreal' }
    @{ name = '.terraform'; markers = @('*.tf'); kind = 'Terraform' }
)
function Get-PccArtifactKind {
    # 依名稱與同層的標記檔判斷是不是專案產物；不是時回傳 $null。Dir 是產物資料夾的完整路徑。
    # junction／符號連結不算產物：它指向的是別處的資料。
    param([string]$Dir)
    $it = Get-Item -LiteralPath $Dir -Force -ErrorAction SilentlyContinue
    if (-not $it -or -not $it.PSIsContainer -or (Test-PccReparsePoint $it)) { return $null }
    $name = Split-Path $Dir -Leaf; $parent = Split-Path $Dir -Parent
    foreach ($r in $script:PccArtifactRules) {
        if ($r.name -ne $name) { continue }
        foreach ($mk in $r.markers) {
            if (@(Get-ChildItem -LiteralPath $parent -Filter $mk -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count) { return $r.kind }
        }
    }
    return $null
}

# 專案產物重新產生的方式（列在掃描結果裡供參考）
$script:PccArtifactRebuild = @{
    'Node.js' = 'npm install / pnpm install / yarn'; 'Next.js' = 'next build'; 'Nuxt' = 'nuxt build'; 'SvelteKit' = 'vite build'; 'Angular' = 'ng build'
    'Parcel' = 'parcel build'; 'Turborepo' = 'turbo run build'; 'Rust' = 'cargo build'; 'Maven' = 'mvn package'; 'Gradle' = 'gradle build'; '.NET' = 'dotnet build'
    'Python' = 'pip install -r requirements.txt / uv sync'; 'Dart/Flutter' = 'flutter pub get'; 'Flutter' = 'flutter build'; 'Zig' = 'zig build'; 'Elixir' = 'mix deps.get && mix compile'
    'Haskell' = 'stack build / cabal build'; 'PHP' = 'composer install'; 'Unity' = (Msg '用 Unity 重新開啟專案' 'reopen the project in Unity'); 'Unreal' = (Msg '用 Unreal 重新開啟或建置專案' 'reopen or rebuild the project in Unreal'); 'Terraform' = 'terraform init'
}
