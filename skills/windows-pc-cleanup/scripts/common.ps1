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
    Join-Path $PSScriptRoot "..\assets\$name"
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
    public List<string> DeniedSamples = new List<string>();
    // LinkSamples：略過的 junction／資料夾符號連結（最多 20 個）。GitMarkers：走訪途中看到的 .git（檔案或資料夾），
    // 以及看起來是 bare repo 的資料夾（HEAD＋objects＋refs），最多 50 個；用來找出放在 node_modules 等被忽略資料夾裡的其他 git 專案。
    public List<string> LinkSamples = new List<string>();
    public List<string> GitMarkers = new List<string>();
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
            long bytes = 0, files = 0, dirs = 0, cloudB = 0, cloudF = 0, oldB = 0, oldF = 0; int errors = 0, links = 0;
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
                    // bare repo（沒有 .git，資料夾裡直接有 HEAD 檔與 objects、refs 資料夾）也算 git 專案
                    bool bHead = false, bObjects = false, bRefs = false;
                    try {
                        do {
                            string name = d.Name;
                            if (name == "." || name == "..") continue;
                            uint a = d.Attr;
                            string full = dir + @"\" + name;
                            bool isLink = (a & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0;
                            if (!isLink && String.Equals(name, ".git", StringComparison.OrdinalIgnoreCase)) { lock (res.GitMarkers) { if (res.GitMarkers.Count < 2000) res.GitMarkers.Add(full); } }
                            if (!isLink) {
                                bool isD = (a & DIR) != 0;
                                if (!isD && String.Equals(name, "HEAD", StringComparison.OrdinalIgnoreCase)) bHead = true;
                                else if (isD && String.Equals(name, "objects", StringComparison.OrdinalIgnoreCase)) bObjects = true;
                                else if (isD && String.Equals(name, "refs", StringComparison.OrdinalIgnoreCase)) bRefs = true;
                            }
                            if ((a & DIR) != 0) {
                                if (isLink) { links++; lock (res.LinkSamples) { if (res.LinkSamples.Count < 2000) res.LinkSamples.Add(full); } continue; }
                                if (sk.Contains(full)) continue;
                                kids.Add(new KeyValuePair<string, int[]>(full, isParent ? Add(bk, NewBucket(dir, full, false)) : bk));
                                continue;
                            }
                            long len = ((long)d.SizeHigh << 32) | d.SizeLow;
                            if ((a & (OFFLINE | RECALL_ON_DATA)) != 0) { cloudB += len; cloudF++; continue; }
                            dirBytes += len; dirFiles++;
                            long wt = ((long)(uint)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime;
                            if (wt < oldCut) { oldB += len; oldF++; }
                            if (minBig > 0 && len >= minBig) {
                                PccBigFile f = new PccBigFile(); f.Path = full; f.Bytes = len;
                                f.LastWrite = SafeFileTime(wt);
                                lock (res.BigFiles) res.BigFiles.Add(f);
                            }
                        } while (FindNextFileW(h, out d));
                    } finally { FindClose(h); }
                    // .git 資料夾本身也有 HEAD、objects、refs，已經以名稱記錄過，不重複記成 bare repo
                    if (bHead && bObjects && bRefs && !dir.EndsWith(@"\.git", StringComparison.OrdinalIgnoreCase)) { lock (res.GitMarkers) { if (res.GitMarkers.Count < 2000) res.GitMarkers.Add(dir); } }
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
public class PccFindHit { public string Path; public string Parent; public string Name; public bool IsDir; public int Depth; }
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
    // matchFiles：檔案也算（git worktree 的 .git 是檔案）。skipNames：不進入的資料夾名稱。skipPaths：不進入的完整路徑。
    // maxDirs：最多列舉幾個資料夾，超過就停止並標記 Truncated。
    public static PccFindResult Find(string root, int maxDepth, string[] match, bool matchFiles, string[] skipNames, string[] skipPaths, long maxDirs) {
        PccFindResult res = new PccFindResult();
        HashSet<string> m = new HashSet<string>(match ?? new string[0], StringComparer.OrdinalIgnoreCase);
        HashSet<string> sn = new HashSet<string>(skipNames ?? new string[0], StringComparer.OrdinalIgnoreCase);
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
                    if (isDir && (d.Attr & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0) { res.SkippedLinks++; continue; }
                    if (m.Contains(name) && (isDir || matchFiles)) {
                        PccFindHit hit = new PccFindHit(); hit.Path = full; hit.Parent = dir; hit.Name = name; hit.IsDir = isDir; hit.Depth = depth + 1;
                        res.Hits.Add(hit);
                        continue;
                    }
                    if (!isDir) continue;
                    if (sn.Contains(name) || sp.Contains(full)) continue;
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
    param([string]$Root, [int]$MaxDepth = 8, [string[]]$Match, [switch]$MatchFiles, [string[]]$SkipNames = @(), [string[]]$SkipPaths = @(), [int64]$MaxDirs = 200000)
    Initialize-PccFinder
    [PccFinder]::Find($Root, $MaxDepth, [string[]]@($Match), [bool]$MatchFiles, [string[]]@($SkipNames), [string[]]@($SkipPaths), $MaxDirs)
}

# ---- 找 git 專案的預設範圍 ----
# 預設只找常見的開發資料夾，不掃整個使用者資料夾或磁碟根目錄：下載、桌面、OneDrive、暫存、AppData 這類放別人給的檔案或同步資料的地方不找，
# 避免對來路不明的 repo 執行 git（repo 的設定可能指到網路位置）。使用者可用 -Roots 自己指定其他位置。
$script:PccGitScanSkipNames = @('Downloads', 'Desktop', '桌面', '下載', 'Temp', 'OneDrive', 'AppData')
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
    if ($env:USERPROFILE) { foreach ($n in 'Downloads', 'Desktop', 'AppData', 'OneDrive') { $list.Add([System.IO.Path]::Combine($env:USERPROFILE, $n)) } }
    @($list | Select-Object -Unique)
}
function Get-PccGitDefaultRoots {
    # 預設要找 git 專案的資料夾：使用者資料夾底下的 source、repos、Code、Projects、dev、GitHub 與「文件\GitHub」，
    # 以及每顆磁碟根目錄的 Code、src、repos、Projects、dev、GitHub。只列出存在的資料夾；在 Excluded 底下、在網路上的不列出（放在 Skipped）。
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
        if (-not (Test-Path -LiteralPath $c -PathType Container)) { continue }
        $real = Resolve-PccRealPath $c
        if (-not $real) { continue }
        if (Test-PccPathRemote $real) { $skipped.Add([pscustomobject]@{ Path = $c; Reason = 'network' }); continue }
        $real = Get-PccResolved $real
        if (@($Excluded | Where-Object { $_ -and ((Test-PccUnder $real $_) -or (Test-PccUnder $c $_)) }).Count) { $skipped.Add([pscustomobject]@{ Path = $c; Reason = 'excluded' }); continue }
        if (@($roots | Where-Object { Test-PccUnder $real $_ }).Count) { continue }
        foreach ($r in @($roots | Where-Object { Test-PccUnder $_ $real })) { [void]$roots.Remove($r) }
        $roots.Add($real)
    }
    [pscustomobject]@{ Roots = $roots.ToArray(); Skipped = $skipped.ToArray() }
}

# ---- 網路路徑預檢（不經過 git） ----
# git 讀設定與物件時會照路徑開檔：repo 設定或 .git 檔裡的 UNC 路徑（\\主機\分享）會讓 git 經 SMB 連到其他電腦（可能送出 NTLM 認證）。
# 執行任何 git 指令前，先由 PowerShell 自己讀這些檔案檢查；本身也不會跟著 UNC 或指向網路的連結去讀檔。
function Get-PccLinkTarget([string]$Path) {
    # 只讀連結本身記錄的目標，不跟進；不是 junction／符號連結（例如 OneDrive 的雲端檔）時回傳 $null
    try {
        $i = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $t = if ($i.PSObject.Properties['LinkTarget'] -and $i.LinkTarget) { $i.LinkTarget } elseif ($i.PSObject.Properties['Target']) { @($i.Target)[0] } else { $null }
        if (-not $t) { return $null }
        $t = "$t"
        if ($t -notmatch '^([A-Za-z]:|\\\\|//)') { $t = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Path), $t) }
        $t
    } catch { $null }
}
function Test-PccPathRemote([string]$Path, [int]$Depth = 0) {
    # 路徑是否會連到其他電腦：UNC（\\主機、//主機、\\?\UNC\）、帶主機名稱的 file://、網路磁碟機，或路徑上的連結指向這些位置。
    # 無法判斷的相對路徑由呼叫端先解析；這裡只做字串判斷與讀取本機連結本身的屬性。
    if (-not $Path) { return $false }
    $p = $Path.Trim().Trim('"')
    if ($p -match '^(?i)file:(//|\\\\)([^/\\]*)(.*)$') {
        if ($Matches[2]) { return $true }
        $p = $Matches[3] -replace '^[/\\]', ''
    }
    $p = $p -replace '/', '\'
    if ($p -match '^\\\\[?.]\\([A-Za-z]:\\.*)$') { $p = $Matches[1] }
    elseif ($p -match '^\\\\[?.]\\Volume\{') { return $false }
    elseif ($p.StartsWith('\\')) { return $true }
    if ($p -notmatch '^[A-Za-z]:') { return $false }
    try { if ((New-Object System.IO.DriveInfo ($p.Substring(0, 1))).DriveType -eq [System.IO.DriveType]::Network) { return $true } } catch { }
    if ($Depth -ge 8) { return $true }
    try { $p = [System.IO.Path]::GetFullPath($p) } catch { return $false }
    $cur = $p.Substring(0, 3)
    foreach ($part in ($p.Substring(3) -split '\\' | Where-Object { $_ })) {
        $cur = [System.IO.Path]::Combine($cur, $part)
        $attr = try { [System.IO.File]::GetAttributes($cur) } catch { return $false }
        if ($attr -band [System.IO.FileAttributes]::ReparsePoint) {
            $t = Get-PccLinkTarget $cur
            if ($t -and (Test-PccPathRemote $t ($Depth + 1))) { return $true }
        }
    }
    $false
}
function ConvertFrom-PccGitConfigValue([string]$Raw) {
    # git 設定值：去掉引號、處理跳脫字元，引號外的 # 或 ; 之後是註解
    $sb = New-Object System.Text.StringBuilder
    $inQ = $false; $i = 0; $trailWs = 0
    while ($i -lt $Raw.Length) {
        $c = $Raw[$i]
        if ($c -eq '\' -and $i + 1 -lt $Raw.Length) {
            $n = [string]$Raw[$i + 1]
            if ($n -ceq 'n' -or $n -ceq 't' -or $n -ceq 'b') { [void]$sb.Append(' ') } else { [void]$sb.Append($n) }
            $i += 2; $trailWs = 0; continue
        }
        if ($c -eq '"') { $inQ = -not $inQ; $i++; $trailWs = 0; continue }
        if (-not $inQ -and ($c -eq '#' -or $c -eq ';')) { break }
        if (-not $inQ -and [char]::IsWhiteSpace($c)) { $trailWs++ } else { $trailWs = 0 }
        [void]$sb.Append($c); $i++
    }
    $s = $sb.ToString()
    if ($trailWs) { $s = $s.Substring(0, $s.Length - $trailWs) }
    $s.Trim()
}
function Get-PccGitLineProblem([string]$Line, [switch]$Config) {
    # 極保守的逐行檢查（不模擬 git 的完整解析）：可疑就回傳說明，否則回傳 $null。
    # - 行尾是反斜線（git 的接續行；含註解行）、含 %(prefix)、含 file:
    # - 含兩個連續的分隔字元（\\、//、\/、/\），「協定://」（兩個字母以上、不是 file）除外。設定檔先依 git 規則處理跳脫字元與引號再檢查
    # - 任何 X:\ 形式的磁碟代號是網路磁碟機
    if ($Line -match '\\\s*$') { return 'line ends with a backslash (continuation)' }
    if ($Line -match '%\(prefix\)') { return 'contains %(prefix)' }
    if ($Line -match '(?i)file:') { return 'contains file:' }
    $t = $Line
    if ($Config) {
        $t = [regex]::Replace($t, '\\(.)', [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            $ch = $m.Groups[1].Value
            if ($ch -ceq 'n' -or $ch -ceq 't' -or $ch -ceq 'b') { ' ' } elseif ($ch -eq '\' -or $ch -eq '"') { $ch } else { $m.Value }
        })
    }
    $t = $t.Replace('"', '')
    $u = [regex]::Replace($t, '(?<![A-Za-z0-9+.-])[A-Za-z][A-Za-z0-9+.-]+://', [System.Text.RegularExpressions.MatchEvaluator] { param($m) '' })
    if ($u -match '[\\/]{2}') { return 'two consecutive path separators (possible UNC path)' }
    foreach ($m in [regex]::Matches($t, '(?<![A-Za-z0-9])([A-Za-z]):[\\/]')) {
        try { if ((New-Object System.IO.DriveInfo ($m.Groups[1].Value)).DriveType -eq [System.IO.DriveType]::Network) { return "network drive $($m.Groups[1].Value):" } } catch { }
    }
    $null
}
function Get-PccNonEmptyLines([string]$File) { try { @([System.IO.File]::ReadAllLines($File) | Where-Object { $_.Trim() }) } catch { @() } }
function Test-PccGitRawFile([string]$File, [switch]$Config, [string]$Label) {
    # 讀一個 git 會讀的檔案的原始文字並逐行檢查；回傳發現的問題（字串）。檔案本身在網路上、是連結、讀不到都算問題。
    $name = if ($Label) { $Label } else { $File }
    if (Test-PccPathRemote $File) { return @("network: $name is on the network ($File)") }
    $attr = try { [System.IO.File]::GetAttributes($File) } catch { return @("unverified: $name could not be read") }
    if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { return @("unverified: $name is a junction or symbolic link") }
    # 直接在 try 裡指定：只有一行時才不會被展開成字串
    $lines = $null
    try { $lines = [System.IO.File]::ReadAllLines($File) } catch { return @("unverified: $name could not be read") }
    $out = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $why = Get-PccGitLineProblem $lines[$i] -Config:$Config
        if ($why) {
            $kind = if ($why -match 'separators|network drive') { 'network' } else { 'unverified' }
            $out.Add("${kind}: $name line $($i + 1): $why")
        }
    }
    @($out)
}
function Get-PccGitConfigEntries([string]$File) {
    # 讀 git 設定檔（呼叫前先用 Test-PccGitRawFile 確認沒有接續行等可疑寫法）：一行一個，回傳 Key 與 Value。
    # 區段標頭看不懂時回傳一個 Key 為 '?' 的項目，呼叫端視為無法確認。
    $lines = $null
    try { $lines = [System.IO.File]::ReadAllLines($File) } catch { return @([pscustomobject]@{ Key = '?'; Value = 'unreadable' }) }
    $section = ''
    foreach ($raw in $lines) {
        $l = $raw.Trim()
        if (-not $l -or $l[0] -eq '#' -or $l[0] -eq ';') { continue }
        if ($l[0] -eq '[') {
            $m = [regex]::Match($l, '^\[\s*([A-Za-z0-9.-]+)(?:\s+"((?:[^"\\]|\\.)*)")?\s*\](.*)$')
            if (-not $m.Success) { [pscustomobject]@{ Key = '?'; Value = $l }; $section = '?'; continue }
            $section = $m.Groups[1].Value.ToLowerInvariant()
            if ($m.Groups[2].Success) { $section += '.' + ($m.Groups[2].Value -replace '\\(.)', '$1') }
            $l = $m.Groups[3].Value.Trim()
            if (-not $l -or $l[0] -eq '#' -or $l[0] -eq ';') { continue }
        }
        $m = [regex]::Match($l, '^([A-Za-z][A-Za-z0-9-]*)\s*(?:=(.*))?$')
        if (-not $m.Success) { [pscustomobject]@{ Key = '?'; Value = $l }; continue }
        [pscustomobject]@{ Key = "$section.$($m.Groups[1].Value.ToLowerInvariant())"; Value = $(if ($m.Groups[2].Success) { ConvertFrom-PccGitConfigValue $m.Groups[2].Value } else { '' }) }
    }
}
function Resolve-PccGitPath([string]$Value, [string]$Base) {
    # git 設定裡的路徑：~ 是使用者資料夾，相對路徑以 Base 為準。%(prefix) 由逐行檢查擋下，這裡原樣回傳（不會被當成本機）
    $v = $Value.Trim()
    if (-not $v) { return $null }
    if ($v -match '^([A-Za-z]:|[\\/]{2})' -or $v -match '^(?i)file:' -or $v.StartsWith('%(')) { return $v }
    try {
        if ($v -match '^~[/\\]') { return [System.IO.Path]::Combine($env:USERPROFILE, $v.Substring(2)) }
        if (-not $Base) { return $v }
        if ($v -match '^[/\\]') { return ($Base.Substring(0, 2) + $v) }
        [System.IO.Path]::Combine($Base, $v)
    } catch { $v }
}
function Get-PccWalkNetworkRisk($Walk) {
    # 走訪結果（Invoke-PccWalk）裡 git 可能會讀到的東西：資料夾連結指向哪裡、每個 .git 檔的內容、每個 .git 資料夾或 bare repo 的 commondir。
    # 太多而沒有全部記錄時，視為無法確認。
    $out = New-Object System.Collections.Generic.List[string]
    if ($Walk.SkippedLinks -gt $Walk.LinkSamples.Count) { $out.Add("unverified: too many junctions or symbolic links to check ($($Walk.SkippedLinks))") }
    foreach ($l in $Walk.LinkSamples) {
        $t = Get-PccLinkTarget $l
        if (-not $t) { $out.Add("unverified: link target could not be read: $l") }
        elseif (Test-PccPathRemote $t) { $out.Add("network: link points to the network: $l -> $t") }
    }
    if ($Walk.GitMarkers.Count -ge 2000) { $out.Add('unverified: too many git repositories inside to check') }
    foreach ($g in $Walk.GitMarkers) {
        if (Test-Path -LiteralPath $g -PathType Leaf) { foreach ($x in (Test-PccGitRawFile $g -Label $g)) { $out.Add($x) } }
        else {
            $cf = [System.IO.Path]::Combine($g, 'commondir')
            if (Test-Path -LiteralPath $cf -PathType Leaf) { foreach ($x in (Test-PccGitRawFile $cf -Label $cf)) { $out.Add($x) } }
        }
    }
    @($out)
}
function Get-PccGitNetworkRisk {
    # 在 Path（或它往上第一個 git 專案）執行 git 前的預檢，採極保守規則（不模擬 git 的完整解析）。回傳發現的問題，沒有就回傳空陣列。
    # 每筆以「network:」（確定指到網路）或「unverified:」（無法確認安全）開頭。
    # 檢查：專案位置；.git 檔；commondir；config、config.worktree 與 include／includeIf 找得到的檔案（最多 10 層）；
    # objects/info/alternates（遞迴）、http-alternates；worktrees/*/gitdir；.gitmodules；git 資料夾裡的連結。
    # 這些檔案逐行用 Get-PccGitLineProblem 檢查；設定裡指到路徑的鍵（include、core.worktree、excludesFile、attributesFile、hooksPath、
    # mailmap.file）再解析成實際位置，確認不在網路上、路徑上沒有指向網路的連結。
    param([Parameter(Mandatory)][string]$Path)
    $found = New-Object System.Collections.Generic.List[string]
    $addAll = { param($list) foreach ($x in @($list)) { if ($x) { $found.Add($x) } } }
    if (Test-PccPathRemote $Path) { $found.Add("network: the folder is on the network ($Path)"); return @($found) }
    $dir = try { [System.IO.Path]::GetFullPath($Path) } catch { $found.Add("unverified: invalid path ($Path)"); return @($found) }
    if ($dir.Length -gt 3) { $dir = $dir.TrimEnd('\') }
    # 和 git 一樣從這個資料夾往上找 .git（檔案或資料夾）或 bare repo
    $gitDir = $null; $work = $null
    while ($dir) {
        $dg = [System.IO.Path]::Combine($dir, '.git')
        if (Test-PccPathRemote $dg) { $found.Add("network: .git points to the network ($dg)"); return @($found) }
        $attr = try { [System.IO.File]::GetAttributes($dg) } catch { $null }
        if ($null -ne $attr) {
            if ($attr -band [System.IO.FileAttributes]::ReparsePoint) { $found.Add("unverified: .git is a junction or symbolic link ($dg)"); return @($found) }
            if ($attr -band [System.IO.FileAttributes]::Directory) { $gitDir = $dg; $work = $dir; break }
            & $addAll (Test-PccGitRawFile $dg -Label $dg)
            if ($found.Count) { return @($found) }
            $line = @(Get-PccNonEmptyLines $dg)
            if ($line.Count -ne 1 -or $line[0] -notmatch '^gitdir: (.+?)\s*$') { $found.Add("unverified: .git file is not a single gitdir line ($dg)"); return @($found) }
            $gitDir = Resolve-PccGitPath $Matches[1] $dir; $work = $dir
            if (Test-PccPathRemote $gitDir) { $found.Add("network: gitdir points to the network ($gitDir)"); return @($found) }
            break
        }
        if ((Test-Path -LiteralPath ([System.IO.Path]::Combine($dir, 'HEAD')) -PathType Leaf) -and (Test-Path -LiteralPath ([System.IO.Path]::Combine($dir, 'objects')) -PathType Container) -and (Test-Path -LiteralPath ([System.IO.Path]::Combine($dir, 'refs')) -PathType Container)) { $gitDir = $dir; break }
        $parent = [System.IO.Path]::GetDirectoryName($dir)
        if (-not $parent -or $parent -eq $dir) { break }
        $dir = $parent
    }
    if (-not $gitDir) { return @($found) }
    # 走訪需要完整、正規化的路徑（gitdir 可能是相對路徑或用 /）
    $gitDir = try { [System.IO.Path]::GetFullPath($gitDir).TrimEnd('\') } catch { $found.Add("unverified: invalid gitdir ($gitDir)"); return @($found) }
    if (-not (Test-Path -LiteralPath $gitDir -PathType Container)) { return @($found) }
    $common = $gitDir
    $cdf = [System.IO.Path]::Combine($gitDir, 'commondir')
    if (Test-Path -LiteralPath $cdf) {
        & $addAll (Test-PccGitRawFile $cdf -Label 'commondir')
        if ($found.Count) { return @($found) }
        $v = @(Get-PccNonEmptyLines $cdf)
        if ($v.Count -ne 1) { $found.Add('unverified: commondir is not a single line'); return @($found) }
        $common = Resolve-PccGitPath $v[0].Trim() $gitDir
        if (Test-PccPathRemote $common) { $found.Add("network: commondir points to the network ($common)"); return @($found) }
        $common = try { [System.IO.Path]::GetFullPath($common).TrimEnd('\') } catch { $found.Add("unverified: invalid commondir ($common)"); return @($found) }
        if (-not (Test-Path -LiteralPath $common -PathType Container)) { $found.Add("unverified: commondir does not exist ($common)"); return @($found) }
    }
    # git 資料夾裡的連結（git 會跟著讀）。gitDir 通常在 common 的 worktrees 底下，只走一次
    $gitDirs = @($common); if (-not (Test-PccUnder $gitDir $common)) { $gitDirs += $gitDir }
    foreach ($gd in $gitDirs) {
        $gw = Invoke-PccWalk -Root $gd
        if ($gw.SkippedLinks -gt 0) { $found.Add("unverified: junction or symbolic link inside the git folder ($(@($gw.LinkSamples)[0]))") }
        if ($gw.Errors -gt 0) { $found.Add("unverified: $($gw.Errors) folders inside the git folder could not be read") }
    }
    # 設定檔與 include 鏈（includeIf 不管條件一律檢查）
    $pathKeys = @('core.worktree', 'core.excludesfile', 'core.attributesfile', 'core.hookspath', 'mailmap.file')
    $visited = @{}
    $queue = New-Object System.Collections.Generic.Queue[object]
    foreach ($f in @([System.IO.Path]::Combine($common, 'config'), [System.IO.Path]::Combine($common, 'config.worktree'), [System.IO.Path]::Combine($gitDir, 'config.worktree'))) { $queue.Enqueue(@($f, 0, $false)) }
    if ($work) { $queue.Enqueue(@([System.IO.Path]::Combine($work, '.gitmodules'), 0, $true)) }
    while ($queue.Count) {
        $item = $queue.Dequeue(); $f = $item[0]; $depth = $item[1]; $isModules = $item[2]
        $k = $f.ToLowerInvariant()
        if ($visited.ContainsKey($k)) { continue }
        $visited[$k] = $true
        if (Test-PccPathRemote $f) { $found.Add("network: config file is on the network ($f)"); continue }
        if (-not (Test-Path -LiteralPath $f)) { continue }   # git 會略過不存在的 include
        $probs = @(Test-PccGitRawFile $f -Config -Label $f)
        if ($probs.Count) { & $addAll $probs; continue }
        foreach ($e in (Get-PccGitConfigEntries $f)) {
            if ($e.Key -eq '?' -or $e.Key.StartsWith('?.')) { $found.Add("unverified: unsupported config syntax in $f ($($e.Value))"); break }
            if ($isModules) { continue }
            $key = $e.Key.ToLowerInvariant()
            $isInc = ($key -eq 'include.path' -or $key -match '^includeif\..*\.path$')
            if (-not $isInc -and $pathKeys -notcontains $key) { continue }
            $base = if ($isInc) { [System.IO.Path]::GetDirectoryName($f) } elseif ($key -eq 'core.worktree') { $gitDir } elseif ($work) { $work } else { $gitDir }
            $target = Resolve-PccGitPath $e.Value $base
            if (-not $target) { continue }
            if ($target.StartsWith('%(')) { $found.Add("unverified: $($e.Key) = $($e.Value)"); continue }
            if (Test-PccPathRemote $target) { $found.Add("network: $($e.Key) = $($e.Value)"); continue }
            if ($isInc) {
                if ($depth -ge 10) { $found.Add("unverified: include too deep ($($e.Value))"); continue }
                $queue.Enqueue(@($target, ($depth + 1), $false))
            }
        }
    }
    # 物件庫的 alternates（遞迴）與 http-alternates
    $objQueue = New-Object System.Collections.Generic.Queue[object]
    $objQueue.Enqueue(@([System.IO.Path]::Combine($common, 'objects'), 0))
    $seenObj = @{}
    while ($objQueue.Count) {
        $item = $objQueue.Dequeue(); $od = $item[0]; $depth = $item[1]
        if ($seenObj.ContainsKey($od.ToLowerInvariant())) { continue }
        $seenObj[$od.ToLowerInvariant()] = $true
        if (Test-PccPathRemote $od) { $found.Add("network: alternate object folder is on the network ($od)"); continue }
        if (Test-Path -LiteralPath ([System.IO.Path]::Combine($od, 'info\http-alternates'))) { $found.Add('unverified: objects/info/http-alternates exists') }
        $af = [System.IO.Path]::Combine($od, 'info\alternates')
        if (-not (Test-Path -LiteralPath $af)) { continue }
        $probs = @(Test-PccGitRawFile $af -Label $af)
        if ($probs.Count) { & $addAll $probs; continue }
        foreach ($line in @(Get-PccNonEmptyLines $af)) {
            $v = $line.Trim()
            if (-not $v -or $v.StartsWith('#')) { continue }
            if ($v.StartsWith('"')) { $found.Add("unverified: quoted alternates entry ($v)"); continue }
            $alt = Resolve-PccGitPath $v $od
            if (Test-PccPathRemote $alt) { $found.Add("network: objects/info/alternates = $v"); continue }
            if ($depth -ge 5) { $found.Add("unverified: alternates too deep ($v)"); continue }
            if ($alt) { $objQueue.Enqueue(@($alt, ($depth + 1))) }
        }
    }
    # 其他 worktree 的位置（git worktree list／prune 會去檢查）
    $wtd = [System.IO.Path]::Combine($common, 'worktrees')
    if (Test-Path -LiteralPath $wtd -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $wtd -Force -ErrorAction SilentlyContinue)) {
            if (-not $d.PSIsContainer) { continue }
            $wcd = [System.IO.Path]::Combine($d.FullName, 'commondir')
            if (Test-Path -LiteralPath $wcd) { & $addAll (Test-PccGitRawFile $wcd -Label "worktrees/$($d.Name)/commondir") }
            $gf = [System.IO.Path]::Combine($d.FullName, 'gitdir')
            if (-not (Test-Path -LiteralPath $gf)) { continue }
            $probs = @(Test-PccGitRawFile $gf -Label "worktrees/$($d.Name)/gitdir")
            if ($probs.Count) { & $addAll $probs; continue }
            $v = @(Get-PccNonEmptyLines $gf)
            if ($v.Count -ne 1) { $found.Add("unverified: worktrees/$($d.Name)/gitdir is not a single line"); continue }
            if (Test-PccPathRemote (Resolve-PccGitPath $v[0].Trim() $d.FullName)) { $found.Add("network: worktrees/$($d.Name)/gitdir = $($v[0].Trim())") }
        }
    }
    # .gitmodules 列出的子模組的 .git 檔（沒列在 .gitmodules 的 gitlink 由呼叫端走訪工作目錄時找出，見 Get-PccWalkNetworkRisk）
    $gm = if ($work) { [System.IO.Path]::Combine($work, '.gitmodules') } else { $null }
    if ($gm -and $visited.ContainsKey($gm.ToLowerInvariant()) -and (Test-Path -LiteralPath $gm -PathType Leaf) -and -not @($found).Count) {
        foreach ($e in (Get-PccGitConfigEntries $gm)) {
            if ($e.Key -notmatch '^submodule\..*\.path$' -or -not $e.Value) { continue }
            $sg = try { [System.IO.Path]::Combine($work, $e.Value, '.git') } catch { $found.Add("unverified: submodule path ($($e.Value))"); continue }
            if (Test-PccPathRemote $sg) { $found.Add("network: submodule .git = $sg"); continue }
            if (-not (Test-Path -LiteralPath $sg -PathType Leaf)) { continue }
            $probs = @(Test-PccGitRawFile $sg -Label "submodule .git ($($e.Value))")
            if ($probs.Count) { & $addAll $probs; continue }
            $line = @(Get-PccNonEmptyLines $sg)
            if ($line.Count -eq 1 -and $line[0] -match '^gitdir: (.+?)\s*$' -and (Test-PccPathRemote (Resolve-PccGitPath $Matches[1] ([System.IO.Path]::GetDirectoryName($sg))))) { $found.Add("network: submodule gitdir = $($Matches[1])") }
        }
    }
    @($found)
}
function Get-PccGitNetworkRiskCached([string]$Path) {
    # 同一個程序裡，同一個資料夾只預檢一次（掃描與 Invoke-PccGit 共用）
    if (-not $script:PccNetRisk) { $script:PccNetRisk = @{} }
    $rk = $Path.ToLowerInvariant()
    if (-not $script:PccNetRisk.ContainsKey($rk)) { $script:PccNetRisk[$rk] = @(Get-PccGitNetworkRisk -Path $Path) }
    @($script:PccNetRisk[$rk])
}
function Get-PccNetworkReasonCode([string[]]$Findings) {
    # 有確定指到網路的項目用 network-path，否則（只是無法確認）用 unverified-paths
    if (@($Findings | Where-Object { $_ -like 'network:*' }).Count) { 'network-path' } else { 'unverified-paths' }
}

# ---- 執行 git ----
# 不存在的 hooks 資料夾：每次執行都把 core.hooksPath 指到這裡，讓 repo 裡的 hook（例如 fetch 時的 reference-transaction）不會執行。
# 放在 Windows 資料夾底下並帶亂數，一般權限無法事先建立。
$script:PccNoHooksDir = Join-Path $env:SystemRoot ('pcc-no-hooks-' + [guid]::NewGuid().ToString('N'))
function Invoke-PccGit {
    # 在指定的 repo 執行一個 git 指令，回傳 Code、Out、Err、TimedOut。不會等待鍵盤輸入：
    # 關閉 git 的帳密提示與 Git Credential Manager 的互動視窗，標準輸入直接關閉；逾時會結束整個程序樹（含 ssh、認證程式）。
    # 不會改變 git 的安全設定（例如 safe.directory），遇到「dubious ownership」等錯誤原樣回傳。
    # 一律關閉會從 repo 設定執行指令、連網、或在背景改寫 repo 的功能：core.fsmonitor、hook、簽章驗證（gpg）、askpass、
    # 所有傳輸協定（protocol.*.allow=never；本工具不 fetch）、自動 gc／maintenance；
    # 環境變數 GIT_OPTIONAL_LOCKS=0（git status 不會順手改寫 index）、GIT_NO_LAZY_FETCH=1（partial clone 缺物件時不會自動下載，git 2.44 起）。
    # 這些覆寫會經由 GIT_CONFIG_PARAMETERS 傳給 git 自己啟動的子程序（例如 git worktree remove 內部的 git status、git stash list 內部的 git log）。
    # Config：額外的 -c 參數（Get-PccGitGuard 產生，用來覆寫 repo 設定裡的 filter 指令）。
    # 執行前先做網路路徑預檢（Get-PccGitNetworkRisk，同一個 Repo 只做一次）；有網路路徑就不執行 git，Err 以「network-path:」開頭。
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string[]]$Arguments, [int]$TimeoutSeconds = 30, [string[]]$Config = @())
    $nr = @(Get-PccGitNetworkRiskCached $Repo)
    if ($nr.Count) { return [pscustomobject]@{ Code = -1; Out = ''; Err = (Get-PccNetworkReasonCode $nr) + ': ' + ($nr -join '; '); TimedOut = $false } }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { return [pscustomobject]@{ Code = -1; Out = ''; Err = 'git not found'; TimedOut = $false } }
    $safe = @('--no-pager', '-C', $Repo, '-c', 'core.quotepath=off', '-c', 'credential.interactive=never', '-c', 'color.ui=false',
        '-c', 'core.fsmonitor=false', '-c', "core.hooksPath=$script:PccNoHooksDir", '-c', 'log.showSignature=false', '-c', 'core.askPass=',
        '-c', 'protocol.allow=never', '-c', 'protocol.file.allow=never', '-c', 'protocol.git.allow=never', '-c', 'protocol.ssh.allow=never',
        '-c', 'protocol.http.allow=never', '-c', 'protocol.https.allow=never', '-c', 'protocol.ext.allow=never',
        '-c', 'status.showUntrackedFiles=normal', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false',
        '-c', 'log.mailmap=false', '-c', 'mailmap.file=', '-c', 'mailmap.blob=')
    $all = $safe + @($Config) + $Arguments
    # Windows PowerShell 5.1 沒有 ArgumentList，自己依 Windows 命令列規則加引號
    $quoted = foreach ($a in $all) {
        if ($a -eq '') { '""' }
        elseif ($a -notmatch '[\s"]') { $a }
        else { '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"' }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $git.Source
    $psi.Arguments = $quoted -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $psi.StandardOutputEncoding = $utf8; $psi.StandardErrorEncoding = $utf8
    $psi.WorkingDirectory = $env:SystemRoot
    foreach ($kv in @{ GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never'; GIT_ASKPASS = ''; SSH_ASKPASS = ''; GIT_OPTIONAL_LOCKS = '0'; GIT_NO_LAZY_FETCH = '1'; LC_ALL = 'C'; LANG = 'C' }.GetEnumerator()) {
        $psi.EnvironmentVariables[$kv.Key] = $kv.Value
    }
    try { $p = [System.Diagnostics.Process]::Start($psi) } catch { return [pscustomobject]@{ Code = -1; Out = ''; Err = $_.Exception.Message; TimedOut = $false } }
    try { $p.StandardInput.Close() } catch { }
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    $timedOut = $false
    if (-not $p.WaitForExit([int]([math]::Max(1, $TimeoutSeconds) * 1000))) {
        $timedOut = $true
        # 只結束自己啟動的這個 git 與它的子程序
        try { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $p.Id 2>&1 | Out-Null } catch { }
        try { $p.Kill() } catch { }
        [void]$p.WaitForExit(5000)
    } else { $p.WaitForExit() }
    $o = ''; $e = ''
    try { if ($out.Wait(5000)) { $o = $out.Result } } catch { }
    try { if ($err.Wait(5000)) { $e = $err.Result } } catch { }
    [pscustomobject]@{ Code = $(if ($timedOut) { -1 } else { $p.ExitCode }); Out = "$o".TrimEnd(); Err = "$e".Trim(); TimedOut = $timedOut }
}

function Get-PccGitLines([string]$Text) { @("$Text" -split "`r?`n" | Where-Object { $_ -ne '' }) }

function Get-PccGitGuard {
    # repo 自己的設定（local／worktree 範圍，含它 include 的檔案）可能來自別人（例如下載解壓縮的專案），裡面的 filter 指令不採用：
    # 改回系統或使用者全域設定（system／global，使用者自己的，例如 Git LFS）的值，沒有就設成空值（不執行任何東西）。
    #   filter.<名稱>.clean／smudge／process：git status 比對檔案內容時會執行（clean），git worktree remove 內部的 git status 也會
    # 回傳 Config（給 Invoke-PccGit 的 -c 參數）。其他會執行指令的設定由 Invoke-PccGit 固定關閉，或本工具執行的指令不會用到（見 cleanup-catalog.md）。
    # 讀不到設定（例如 git 太舊，沒有 --show-scope）時 Ok 為 $false，呼叫端不能繼續執行會讀取檔案內容的指令。
    param([Parameter(Mandatory)][string]$Repo)
    $r = Invoke-PccGit -Repo $Repo -Arguments @('config', '--list', '--show-scope', '-z') -TimeoutSeconds 30
    $guard = [pscustomobject]@{ Ok = ($r.Code -eq 0); Error = $r.Err; Config = (New-Object System.Collections.Generic.List[string]); Overridden = (New-Object System.Collections.Generic.List[string]) }
    if (-not $guard.Ok) { return $guard }
    $trusted = @{}   # 鍵 -> system／global／command 範圍最後讀到的值
    $local = New-Object System.Collections.Generic.List[string]
    $parts = "$($r.Out)" -split "`0"
    for ($i = 0; $i + 1 -lt $parts.Count; $i += 2) {
        $scope = $parts[$i]; $entry = $parts[$i + 1]
        $nl = $entry.IndexOf("`n")
        $key = if ($nl -ge 0) { $entry.Substring(0, $nl) } else { $entry }
        $val = if ($nl -ge 0) { $entry.Substring($nl + 1) } else { '' }
        if ($scope -in 'local', 'worktree') { if (-not $local.Contains($key)) { $local.Add($key) } }
        else { $trusted[$key] = $val }
    }
    foreach ($k in $local) {
        if ($k.ToLowerInvariant() -notmatch '^filter\..+\.(clean|smudge|process)$') { continue }
        # -c 用第一個「=」分開鍵與值；鍵裡有「=」就無法覆寫，視為讀取失敗
        if ($k.Contains('=')) { $guard.Ok = $false; $guard.Error = "cannot override config key: $k"; return $guard }
        $guard.Overridden.Add($k)
        $v = if ($trusted.ContainsKey($k)) { $trusted[$k] } else { '' }
        $guard.Config.Add('-c'); $guard.Config.Add("$k=$v")
    }
    $guard
}

# 專案產物：資料夾名稱 + 同層必須有的標記檔（參考 kondo 的做法）。標記檔可用萬用字元。
# 只有在 git 也忽略它（git check-ignore）時才列為可清，所以不會誤刪被版本控制的同名資料夾。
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

# 被 git 忽略、但可以重新產生的常見項目（刪掉不會遺失資料）。其餘被忽略的檔案（例如 .env、本機設定）視為只存在本機的資料。
$script:PccRebuildableIgnored = '^(dist|out|coverage|\.cache|\.eslintcache|\.nyc_output|\.idea|\.vs|logs?|tmp|\.DS_Store|Thumbs\.db|desktop\.ini|.*\.log|.*\.tsbuildinfo|.*\.pyc|\.coverage|htmlcov|\.ruff_cache|\.hypothesis)/?$'
function Get-PccWorktreeState {
    # 用 git status 讀出 worktree 的狀態：已修改、未追蹤、被忽略的本機檔案、被忽略的專案產物資料夾、被忽略但可重新產生的項目（Rebuildable）。
    # Nested：放在這個資料夾裡的其他專案或 worktree（不算在這個 worktree 裡）。
    # --untracked-files=normal：repo 設了 status.showUntrackedFiles=no 時也要看到未追蹤的檔案。
    # --ignore-submodules=all：完全不碰子模組（不讀子模組的 .git 檔與設定，避免被導到網路位置）。
    # 改用 ls-files -s 數出索引裡的 gitlink（子模組或巢狀 repo 的指標，模式 160000，含沒列在 .gitmodules 的）放在 Gitlinks；
    # 呼叫端只要 Gitlinks 大於 0 就保留，因此已暫存的子模組指標變更不會被漏掉。
    param([Parameter(Mandatory)][string]$Path, [string[]]$Nested = @())
    $state = [pscustomobject]@{ Ok = $false; Error = ''; Modified = 0; Untracked = 0; Gitlinks = 0
        IgnoredLocal = (New-Object System.Collections.Generic.List[string]); ArtifactDirs = (New-Object System.Collections.Generic.List[object])
        Rebuildable = (New-Object System.Collections.Generic.List[object]) }
    $guard = Get-PccGitGuard -Repo $Path
    if (-not $guard.Ok) { $state.Error = $guard.Error; return $state }
    $st = Invoke-PccGit -Repo $Path -Config $guard.Config -Arguments @('status', '--porcelain=v1', '--ignored', '--untracked-files=normal', '--ignore-submodules=all', '--no-renames') -TimeoutSeconds 120
    $state.Ok = ($st.Code -eq 0); $state.Error = $st.Err
    if (-not $state.Ok) { return $state }
    $ls = Invoke-PccGit -Repo $Path -Config $guard.Config -Arguments @('ls-files', '-s') -TimeoutSeconds 120
    if ($ls.Code -ne 0) { $state.Ok = $false; $state.Error = $ls.Err; return $state }
    $state.Gitlinks = @(Get-PccGitLines $ls.Out | Where-Object { $_.StartsWith('160000 ') }).Count
    foreach ($l in (Get-PccGitLines $st.Out)) {
        if ($l.Length -lt 4) { continue }
        $xy = $l.Substring(0, 2); $rel = $l.Substring(3).Trim('"')
        if ($xy -ne '??' -and $xy -ne '!!') { $state.Modified++; continue }
        $full = Join-Path $Path ($rel.TrimEnd('/') -replace '/', '\')
        # 其他專案或 worktree 本身（或在它底下）的項目不算在這裡
        if (@($Nested | Where-Object { $_ -and (Test-PccUnder $full $_) }).Count) { continue }
        if ($xy -eq '??') { $state.Untracked++; continue }
        $leaf = Split-Path ($rel.TrimEnd('/')) -Leaf
        $it = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        # junction／符號連結指向別處的資料，不當成可以重新產生的東西
        if ($it -and (Test-PccReparsePoint $it)) { $state.IgnoredLocal.Add($rel); continue }
        $kind = if ($rel.EndsWith('/')) { Get-PccArtifactKind $full } else { $null }
        if ($kind) { $state.ArtifactDirs.Add([pscustomobject]@{ Path = $full; Kind = $kind }) }
        elseif ($leaf -notmatch $script:PccRebuildableIgnored) { $state.IgnoredLocal.Add($rel) }
        else { $state.Rebuildable.Add([pscustomobject]@{ Path = $full; Rel = $rel; IsDir = $rel.EndsWith('/') }) }
    }
    $state
}

# 專案產物重新產生的方式（寫進動作紀錄的還原提示）
$script:PccArtifactRebuild = @{
    'Node.js' = 'npm install / pnpm install / yarn'; 'Next.js' = 'next build'; 'Nuxt' = 'nuxt build'; 'SvelteKit' = 'vite build'; 'Angular' = 'ng build'
    'Parcel' = 'parcel build'; 'Turborepo' = 'turbo run build'; 'Rust' = 'cargo build'; 'Maven' = 'mvn package'; 'Gradle' = 'gradle build'; '.NET' = 'dotnet build'
    'Python' = 'pip install -r requirements.txt / uv sync'; 'Dart/Flutter' = 'flutter pub get'; 'Flutter' = 'flutter build'; 'Zig' = 'zig build'; 'Elixir' = 'mix deps.get && mix compile'
    'Haskell' = 'stack build / cabal build'; 'PHP' = 'composer install'; 'Unity' = (Msg '用 Unity 重新開啟專案' 'reopen the project in Unity'); 'Unreal' = (Msg '用 Unreal 重新開啟或建置專案' 'reopen or rebuild the project in Unreal'); 'Terraform' = 'terraform init'
}
