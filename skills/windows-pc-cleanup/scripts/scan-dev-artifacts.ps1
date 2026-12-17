# 唯讀：找出 AI 工具工作區（Claude Code 暫存 session、Codex 任務、AI 桌面程式在 Packages 裡的快取）、大型映像／封存檔（稀疏檔以實際佔用計算），
# 以及不在 git 專案裡的開發建置產物（Rust target、node_modules、Python venv 等），標出實際佔用、最後寫入、是否看起來正在使用、風險等級與建議清理方式。
# git 專案與 worktree 裡的產物由 scan-git-projects.ps1 判斷（它會看 .gitignore、推送與合併狀態），這裡預設只計數，加 -IncludeGitRepos 才列出。
# 只讀取：不刪除、不搬移、不改設定；不執行 npm、cargo、git 等任何外部工具。
# 結果只寫進工作階段資料夾的 dev-artifacts.json。掃整顆磁碟可能要數分鐘，建議在背景執行。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    # 要走訪的位置；預設是所有本機固定磁碟
    [string[]]$Roots,
    # 走訪深度（根目錄為 0）。找到的建置產物本身一定完整計算大小，不受深度限制
    [int]$MaxDepth = 12,
    # 最近幾小時內有寫入就視為「可能正在使用」
    [int]$RecentHours = 24,
    [int]$MinImageMB = 500,
    [int]$MinArchiveMB = 1024,
    # 小於這個大小的建置產物不逐項列出，只計入各類合計
    [int]$MinItemMB = 10,
    # 也列出 git 專案（含 worktree）裡的建置產物；預設交給 scan-git-projects.ps1
    [switch]$IncludeGitRepos,
    # AI 工具工作區的位置；預設是 %TEMP%\claude、~\.claude\projects、文件\Codex（測試或特殊安裝時可以改）
    [string]$ClaudeTempDir,
    [string]$ClaudeProjectsDir,
    [string[]]$CodexDirs,
    # 不檢查 AI 桌面程式（Claude、ChatGPT、Codex 的 Microsoft Store 版）在 Packages 裡的快取
    [switch]$SkipAppCaches,
    [int]$Threads = [math]::Min(8, [Environment]::ProcessorCount),
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$t0 = Get-Date
$recentCut = (Get-Date).AddHours(-$RecentHours)
$minItem = [int64]$MinItemMB * 1MB

if (-not ('PccDevWalker' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using FT = System.Runtime.InteropServices.ComTypes.FILETIME;
public class PccDevHit { public string Path; public string Kind; public int ParentFlags; public int OwnFlags; }
public class PccDevFile { public string Path; public long Bytes; public DateTime LastWrite; public uint Attr; }
public class PccDevSize { public string Path; public long Bytes; public long Files; public long RecentBytes; public int Errors; public DateTime NewestWrite = DateTime.MinValue; }
public class PccDevScan {
    public string Root; public long Dirs; public int Errors; public int SkippedLinks; public long DepthLimited; public long ToolZoneSkipped; public long InGitRepoSkipped; public double Seconds;
    public List<PccDevHit> Hits = new List<PccDevHit>();
    public List<PccDevFile> Files = new List<PccDevFile>();
    public List<string> DeniedSamples = new List<string>();
}
// 找開發產物的走訪器（與 common.ps1 的 PccWalker 同一套做法：FindFirstFileExW、多執行緒、不跟隨 junction／符號連結）。
// 只負責「找到」：遇到建置產物就記下來、不進入（大小之後用 Invoke-PccWalk 計算），所以每個檔案只會被走訪一次。
public static class PccDevWalker {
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
    public const int F_CARGO = 1, F_PKG = 2, F_PYPROJ = 4, F_SETUP = 8, F_GRADLE = 16, F_CMAKE = 32, F_CACHETAG = 64, F_RUSTC = 128, F_PYVENV = 256, F_LOCK = 512, F_GITDIR = 1024, F_GITFILE = 2048, F_PYREQ = 4096, F_PYHOME = 8192;
    // 不論在哪裡，名稱就表示是工具或程式自己管理的位置（Python 套件目錄、編輯器與工具鏈的使用者資料夾），裡面的 __pycache__、node_modules 不列為建置產物
    static readonly HashSet<string> ZoneNames = new HashSet<string>(new string[] { "site-packages", "dist-packages", ".vscode", ".vscode-insiders", ".vscode-server", ".cursor", ".windsurf", ".cargo", ".rustup", ".nvm", "anaconda3", "miniconda3", "miniforge3", "_npx", "_cacache" }, StringComparer.OrdinalIgnoreCase);

    static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    static string Show(string p) { return p.EndsWith(":") ? p + @"\" : p; }
    static string Trim(string p) { string t = p.TrimEnd('\\'); return t.Length == 0 ? p : t; }
    static string Leaf(string p) { int i = p.LastIndexOf('\\'); return i < 0 ? p : p.Substring(i + 1); }
    static readonly long MaxFileTime = DateTime.MaxValue.ToFileTimeUtc();
    static DateTime SafeFileTime(long wt) {
        if (wt < 0 || wt > MaxFileTime) return DateTime.MinValue;
        try { return DateTime.FromFileTime(wt); } catch (ArgumentOutOfRangeException) { return DateTime.MinValue; }
    }
    static int FileFlag(string n) {
        switch (n.ToLowerInvariant()) {
            case "cargo.toml": return F_CARGO;
            case "package.json": return F_PKG;
            case "pyproject.toml": return F_PYPROJ;
            case "setup.py": case "setup.cfg": return F_SETUP;
            case "build.gradle": case "build.gradle.kts": case "settings.gradle": case "settings.gradle.kts": return F_GRADLE;
            case "cmakelists.txt": return F_CMAKE;
            case "cachedir.tag": return F_CACHETAG;
            case ".rustc_info.json": return F_RUSTC;
            case "pyvenv.cfg": return F_PYVENV;
            case "package-lock.json": case "npm-shrinkwrap.json": case "pnpm-lock.yaml": case "yarn.lock": case "bun.lockb": case "bun.lock": return F_LOCK;
            case "requirements.txt": case "poetry.lock": case "uv.lock": case "pipfile.lock": case "pdm.lock": return F_PYREQ;
            case "python.exe": return F_PYHOME;
        }
        return 0;
    }
    // 只看名稱就能判斷的產物
    static string NameKind(string n) {
        switch (n.ToLowerInvariant()) {
            case "node_modules": return "node-modules";
            case "__pycache__": return "pycache";
            case ".pytest_cache": case ".mypy_cache": return "py-tool-cache";
        }
        return null;
    }
    // 需要上層有專案檔佐證的產物（避免把使用者自己的 build、dist 資料夾誤判成建置輸出）
    static string ParentKind(string n, int pf) {
        switch (n.ToLowerInvariant()) {
            case "target": return (pf & F_CARGO) != 0 ? "rust-target" : null;
            case ".next": case ".nuxt": case ".turbo": return (pf & F_PKG) != 0 ? "js-framework-cache" : null;
            case ".gradle": return (pf & F_GRADLE) != 0 ? "gradle-project-cache" : null;
            case "build": return (pf & (F_PKG | F_PYPROJ | F_SETUP | F_GRADLE | F_CMAKE)) != 0 ? "build-output" : null;
            case "dist": return (pf & (F_PKG | F_PYPROJ | F_SETUP)) != 0 ? "build-output" : null;
        }
        return null;
    }
    // 要看資料夾本身內容才能判斷的產物
    static string OwnKind(string n, int of) {
        string l = n.ToLowerInvariant();
        if ((of & F_PYVENV) != 0 && (l == ".venv" || l == "venv")) return "python-venv";
        if ((of & F_RUSTC) != 0 || ((of & F_CACHETAG) != 0 && l == "target")) return "rust-target";
        if ((of & F_CACHETAG) != 0) return "cachedir-tag";
        return null;
    }

    // 一次量測多個資料夾（每個資料夾單執行緒，多個資料夾平行）：大小、檔案數、最近寫入的大小、最新修改時間。
    // 找到的產物可能有數千個（例如到處都有 __pycache__），逐一從 PowerShell 呼叫 Invoke-PccWalk 太慢。
    // 規則與 PccWalker 相同：不跟隨 junction／符號連結，只在雲端的檔案（OFFLINE、RECALL_ON_DATA）不計入大小。
    public static PccDevSize[] Measure(string[] paths, DateTime recentCut, int threads) {
        PccDevSize[] res = new PccDevSize[paths.Length];
        long cut = recentCut.ToFileTime();
        int next = -1;
        System.Threading.ThreadStart work = delegate {
            while (true) {
                int i = System.Threading.Interlocked.Increment(ref next);
                if (i >= paths.Length) break;
                res[i] = MeasureOne(paths[i], cut);
            }
        };
        int n = Math.Max(1, Math.Min(threads, 32));
        System.Threading.Thread[] ts = new System.Threading.Thread[n];
        for (int t = 0; t < n; t++) { ts[t] = new System.Threading.Thread(work, 256 * 1024); ts[t].IsBackground = true; ts[t].Start(); }
        for (int t = 0; t < n; t++) ts[t].Join();
        return res;
    }
    static PccDevSize MeasureOne(string root, long cut) {
        PccDevSize s = new PccDevSize(); s.Path = root;
        long newest = 0;
        Stack<string> st = new Stack<string>(); st.Push(Trim(root));
        while (st.Count > 0) {
            string dir = st.Pop();
            FindData d;
            IntPtr h = FindFirstFileExW(Long(dir + @"\*"), 1, out d, 0, IntPtr.Zero, 2);
            if (h == new IntPtr(-1)) { if (Marshal.GetLastWin32Error() != 2) s.Errors++; continue; }
            try {
                do {
                    string name = d.Name;
                    if (name == "." || name == "..") continue;
                    if ((d.Attr & DIR) != 0) {
                        if ((d.Attr & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0) continue;
                        st.Push(dir + @"\" + name);
                        continue;
                    }
                    if ((d.Attr & (OFFLINE | RECALL_ON_DATA)) != 0) continue;
                    long len = ((long)d.SizeHigh << 32) | d.SizeLow;
                    long wt = ((long)(uint)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime;
                    s.Bytes += len; s.Files++;
                    if (wt >= cut) s.RecentBytes += len;
                    if (wt > newest) newest = wt;
                } while (FindNextFileW(h, out d));
            } catch (Exception) { s.Errors++; }
            finally { FindClose(h); }
        }
        if (newest > 0) s.NewestWrite = SafeFileTime(newest);
        return s;
    }

    class Item { public string Path; public int Depth; public int ParentFlags; public bool Zone; public bool Repo; }

    // skip：完全不進入的資料夾。zone：工具或程式自己管理的位置（AppData、~\.vscode 等），裡面的 node_modules、venv 是程式的一部分，
    // 不列為建置產物，也不進入名稱就能判斷的產物資料夾；zoneExit：在 zone 裡面但要恢復判斷的位置（例如 Temp）。
    // includeRepos：false 時 git 專案（含 worktree）裡的建置產物只計數、不列出，交給 scan-git-projects.ps1（它會用 .gitignore 與專案狀態判斷）。
    public static PccDevScan Walk(string root, int maxDepth, long minImage, long minArchive, string[] skip, string[] zone, string[] zoneExit, int threads, bool includeRepos) {
        DateTime t0 = DateTime.UtcNow;
        PccDevScan res = new PccDevScan(); res.Root = root;
        Walker w = new Walker(res, maxDepth, minImage, minArchive, Set(skip), Set(zone), Set(zoneExit), includeRepos);
        Item first = new Item(); first.Path = Trim(root); first.Depth = 0; first.ParentFlags = 0;
        first.Zone = w.ZoneOf(first.Path, false);
        w.Work.Push(first); w.Pending = 1;
        int n = Math.Max(1, Math.Min(threads, 32));
        if (n == 1) w.Run();
        else {
            System.Threading.Thread[] ts = new System.Threading.Thread[n];
            for (int i = 0; i < n; i++) { ts[i] = new System.Threading.Thread(w.Run, 256 * 1024); ts[i].IsBackground = true; ts[i].Start(); }
            for (int i = 0; i < n; i++) ts[i].Join();
        }
        res.Seconds = (DateTime.UtcNow - t0).TotalSeconds;
        return res;
    }
    static HashSet<string> Set(string[] a) {
        HashSet<string> s = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (a != null) foreach (string x in a) if (!String.IsNullOrEmpty(x)) s.Add(Trim(x));
        return s;
    }

    class Walker {
        public readonly Stack<Item> Work = new Stack<Item>();
        public int Pending;
        readonly object gate = new object();
        readonly PccDevScan res; readonly int maxDepth; readonly long minImage, minArchive; readonly bool repos;
        readonly HashSet<string> sk, zn, zx;
        public Walker(PccDevScan r, int md, long mi, long ma, HashSet<string> s, HashSet<string> z, HashSet<string> x, bool ir) { res = r; maxDepth = md; minImage = mi; minArchive = ma; sk = s; zn = z; zx = x; repos = ir; }
        public bool ZoneOf(string path, bool inherited) {
            if (zx.Contains(path)) return false;
            if (zn.Contains(path)) return true;
            return inherited;
        }
        void Hit(string path, string kind, int pf, int of) {
            PccDevHit h = new PccDevHit(); h.Path = Show(path); h.Kind = kind; h.ParentFlags = pf; h.OwnFlags = of;
            lock (res.Hits) res.Hits.Add(h);
        }
        long Threshold(string name) {
            int i = name.LastIndexOf('.');
            if (i < 0) return -1;
            switch (name.Substring(i).ToLowerInvariant()) {
                case ".img": case ".iso": case ".vhd": case ".vhdx": case ".vmdk": case ".qcow2": case ".wim": return minImage;
                case ".zip": case ".7z": return minArchive;
            }
            return -1;
        }

        public void Run() {
            long dirs = 0, depthLimited = 0, zoneSkipped = 0, repoSkipped = 0; int errors = 0, links = 0;
            List<Item> kids = new List<Item>();
            List<string> subs = new List<string>();
            List<PccDevFile> big = new List<PccDevFile>();
            while (true) {
                Item cur;
                lock (gate) {
                    while (Work.Count == 0 && Pending > 0) System.Threading.Monitor.Wait(gate);
                    if (Work.Count == 0) break;
                    cur = Work.Pop();
                }
                kids.Clear(); subs.Clear(); big.Clear();
                // 任何例外都只計入錯誤，不能讓執行緒結束（否則 Pending 不會遞減，其他執行緒會永遠等待）
                try {
                    FindData d;
                    IntPtr h = FindFirstFileExW(Long(cur.Path + @"\*"), 1, out d, 0, IntPtr.Zero, 2);
                    if (h == new IntPtr(-1)) {
                        int err = Marshal.GetLastWin32Error();
                        if (err != 2 && err != 18) { errors++; lock (res.DeniedSamples) { if (res.DeniedSamples.Count < 20) res.DeniedSamples.Add(Show(cur.Path)); } }
                    } else {
                        dirs++;
                        int own = 0;
                        try {
                            do {
                                string name = d.Name;
                                if (name == "." || name == "..") continue;
                                uint a = d.Attr;
                                if ((a & DIR) != 0) {
                                    if ((a & REPARSE) != 0 && (d.Reserved0 & NAME_SURROGATE) != 0) { links++; continue; }
                                    if (name == ".git") { own |= F_GITDIR; continue; }
                                    if (name == "conda-meta") own |= F_PYHOME;
                                    subs.Add(name);
                                    continue;
                                }
                                if (name == ".git") own |= F_GITFILE;
                                own |= FileFlag(name);
                                if ((a & (OFFLINE | RECALL_ON_DATA)) != 0) continue;
                                long thr = Threshold(name);
                                if (thr < 0) continue;
                                long len = ((long)d.SizeHigh << 32) | d.SizeLow;
                                if (len < thr) continue;
                                PccDevFile f = new PccDevFile(); f.Path = cur.Path + @"\" + name; f.Bytes = len; f.Attr = a;
                                f.LastWrite = SafeFileTime(((long)(uint)d.Written.dwHighDateTime << 32) | (uint)d.Written.dwLowDateTime);
                                big.Add(f);
                            } while (FindNextFileW(h, out d));
                        } finally { FindClose(h); }

                        string ok = cur.Zone ? null : OwnKind(Leaf(cur.Path), own);
                        // 這個資料夾或上層有 .git（資料夾，或 worktree 的 .git 檔）：在 git 專案裡
                        bool inRepo = cur.Repo || (own & (F_GITDIR | F_GITFILE)) != 0;
                        if (ok != null && cur.Repo && !repos) {
                            repoSkipped++;
                        } else if (ok != null) {
                            Hit(cur.Path, ok, cur.ParentFlags, own);
                        } else {
                            if (big.Count > 0) lock (res.Files) res.Files.AddRange(big);
                            foreach (string sub in subs) {
                                string full = cur.Path + @"\" + sub;
                                if (sk.Contains(full)) continue;
                                // Python 安裝或 conda 環境（有 python.exe 或 conda-meta）底下、以及 ZoneNames 的資料夾：工具自己管理
                                bool z = ZoneOf(full, cur.Zone || (own & F_PYHOME) != 0 || ZoneNames.Contains(sub));
                                string nk = NameKind(sub);
                                if (nk != null) { if (z) zoneSkipped++; else if (inRepo && !repos) repoSkipped++; else Hit(full, nk, own, 0); continue; }
                                if (!z) { string pk = ParentKind(sub, own); if (pk != null) { if (inRepo && !repos) repoSkipped++; else Hit(full, pk, own, 0); continue; } }
                                if (cur.Depth + 1 > maxDepth) { depthLimited++; continue; }
                                Item k = new Item(); k.Path = full; k.Depth = cur.Depth + 1; k.ParentFlags = own; k.Zone = z; k.Repo = inRepo;
                                kids.Add(k);
                            }
                        }
                    }
                } catch (Exception) { errors++; }
                lock (gate) {
                    foreach (Item k in kids) Work.Push(k);
                    Pending += kids.Count - 1;
                    if (kids.Count > 0 || Pending == 0) System.Threading.Monitor.PulseAll(gate);
                }
            }
            lock (res) { res.Dirs += dirs; res.Errors += errors; res.SkippedLinks += links; res.DepthLimited += depthLimited; res.ToolZoneSkipped += zoneSkipped; res.InGitRepoSkipped += repoSkipped; }
        }
    }
}
// 其他唯讀查詢：稀疏檔的實際佔用、檔案是否被其他程式獨占、其他程序的工作目錄
public static class PccDevNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetCompressedFileSizeW(string name, out uint high);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, ref Pbi info, int len, out int ret);
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, out IntPtr info, int len, out int ret);
    [StructLayout(LayoutKind.Sequential)]
    struct Pbi { public IntPtr ExitStatus; public IntPtr PebBaseAddress; public IntPtr AffinityMask; public IntPtr BasePriority; public IntPtr UniqueProcessId; public IntPtr InheritedFrom; }

    static string Long(string p) {
        if (p.StartsWith(@"\\?\")) return p;
        if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
        return @"\\?\" + p;
    }
    // 檔案在磁碟上實際佔用的大小（稀疏檔、壓縮檔會小於名目大小）；失敗回傳 -1
    public static long Allocated(string path) {
        uint hi;
        uint lo = GetCompressedFileSizeW(Long(path), out hi);
        if (lo == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0) return -1;
        return ((long)hi << 32) | lo;
    }
    // 0 = 可以共用讀取；1 = 被其他程式獨占（例如掛載中的虛擬磁碟）；2 = 其他錯誤。只開啟後立即關閉，不讀取內容
    public static int LockState(string path) {
        IntPtr h = CreateFileW(Long(path), 0x80000000, 7, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return Marshal.GetLastWin32Error() == 32 ? 1 : 2;
        CloseHandle(h);
        return 0;
    }
    // 讀取其他 64 位元程序的目前工作目錄（PEB → ProcessParameters → CurrentDirectory）。只讀取記憶體，不修改；失敗回傳 null
    public static string GetCwd(int pid) {
        if (IntPtr.Size != 8) return null;
        IntPtr h = OpenProcess(0x1000 | 0x0010, false, pid);
        if (h == IntPtr.Zero) return null;
        try {
            IntPtr wow; int r;
            if (NtQueryInformationProcess(h, 26, out wow, IntPtr.Size, out r) == 0 && wow != IntPtr.Zero) return null;
            Pbi pbi = new Pbi();
            if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(Pbi)), out r) != 0) return null;
            byte[] b = new byte[8];
            if (!Read(h, pbi.PebBaseAddress + 0x20, b)) return null;
            IntPtr pp = new IntPtr(BitConverter.ToInt64(b, 0));
            byte[] us = new byte[16];
            if (!Read(h, pp + 0x38, us)) return null;
            int len = BitConverter.ToUInt16(us, 0);
            if (len == 0 || len > 65534) return null;
            byte[] s = new byte[len];
            if (!Read(h, new IntPtr(BitConverter.ToInt64(us, 8)), s)) return null;
            return Encoding.Unicode.GetString(s);
        } catch (Exception) { return null; } finally { CloseHandle(h); }
    }
    static bool Read(IntPtr h, IntPtr addr, byte[] buf) {
        IntPtr n;
        return ReadProcessMemory(h, addr, buf, new IntPtr(buf.Length), out n) && n.ToInt64() == buf.Length;
    }
}
'@
}

function Get-PccNorm([string]$p) { if (-not $p) { return '' }; $p = $p -replace '/', '\'; if ($p -like '\\?\*') { $p = $p.Substring(4) }; $p.TrimEnd('\').ToLowerInvariant() }
function Format-PccDate($d) { if ($null -eq $d -or $d -eq [datetime]::MinValue) { '' } else { ([datetime]$d).ToString('yyyy-MM-dd HH:mm') } }

Write-Verbose ("[{0:N1}s] 根目錄" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 根目錄 ----
if (-not $Roots) { $Roots = @(Get-PccDriveSnapshot | ForEach-Object { "$($_.Drive)\" }) }
$resolved = @(foreach ($r in $Roots) { $real = Resolve-PccRealPath $r; if ($real) { $(if ($real -match '^[A-Za-z]:$') { "$real\" } else { $real }) } })
$walkRoots = @($resolved | Where-Object { $x = Get-PccNorm $_; -not ($resolved | Where-Object { $o = Get-PccNorm $_; $o -ne $x -and $x.StartsWith($o + '\') }) } | Sort-Object { Get-PccNorm $_ } -Unique)

# ---- AI 工具工作區的位置（走訪時跳過，另外逐一計算） ----
if (-not $ClaudeTempDir -and $env:TEMP) { $ClaudeTempDir = Join-Path $env:TEMP 'claude' }
$claudeTemp = if ($ClaudeTempDir) { Resolve-PccRealPath $ClaudeTempDir } else { $null }
if (-not $CodexDirs) { $CodexDirs = @((Join-Path $env:USERPROFILE 'Documents\Codex'), (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Codex')) }
$codexRoots = @($CodexDirs | ForEach-Object { Resolve-PccRealPath $_ } | Where-Object { $_ } | Sort-Object { Get-PccNorm $_ } -Unique)

# 完全不進入：系統資料夾、資源回收筒、系統還原資料，以及另外計算的 AI 工作區
$skip = New-Object System.Collections.Generic.List[string]
foreach ($d in Get-PccDriveSnapshot) { foreach ($n in 'Windows', 'Program Files', 'Program Files (x86)', '$Recycle.Bin', 'System Volume Information') { $skip.Add("$($d.Drive)\$n") } }
foreach ($w in $walkRoots) { if ($w -match '^[A-Za-z]:\\?$') { foreach ($n in 'Windows', 'Program Files', 'Program Files (x86)', '$Recycle.Bin', 'System Volume Information') { $skip.Add($w.Substring(0, 2) + "\$n") } } }
if ($env:SystemRoot) { $skip.Add($env:SystemRoot) }
if ($claudeTemp) { $skip.Add($claudeTemp) }
foreach ($c in $codexRoots) { $skip.Add($c) }
# 程式或工具自己管理的位置：裡面的 node_modules、venv 是程式的一部分（VS Code 擴充功能、npm 全域套件、pipx 等），刪了會壞
$U = $env:USERPROFILE
$zone = @($env:APPDATA, $env:LOCALAPPDATA) + @('.vscode', '.vscode-insiders', '.vscode-server', '.cursor', '.windsurf', '.nvm', '.rustup', '.cargo', 'go', '.m2', '.gradle', '.conda', 'anaconda3', 'miniconda3', '.pyenv', '.local', 'scoop', '.bun', '.deno', '.npm', '.codex', '.claude', '.cache' | ForEach-Object { Join-Path $U $_ }) | Where-Object { $_ }
$zoneExit = @($env:TEMP, $env:TMP) | Where-Object { $_ } | ForEach-Object { Resolve-PccRealPath $_ } | Where-Object { $_ }

Write-Verbose ("[{0:N1}s] 程序快照" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 程序快照：命令列、執行檔、工作目錄 ----
$procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessId -ne $PID } | ForEach-Object {
    [pscustomobject]@{
        Pid = [int]$_.ProcessId; Name = "$($_.Name)"
        Cmd = $(if ($_.CommandLine) { ($_.CommandLine -replace '/', '\').ToLowerInvariant() } else { '' })
        Exe = (Get-PccNorm $_.ExecutablePath)
        Cwd = (Get-PccNorm ([PccDevNative]::GetCwd([int]$_.ProcessId)))
    }
})
$cwdReadable = @($procs | Where-Object Cwd).Count
function Get-PccUsers {
    # 回傳「看起來正在使用這個路徑」的程序說明。Project：另外檢查工作目錄在專案資料夾的程序（例如建置產物的上層專案）
    # 這個函式會對每一項、每個程序執行，迴圈內不用管線，避免變慢
    param([string]$Path, [string]$Project, [string[]]$Tokens = @())
    $p = Get-PccNorm $Path; $pre = $p + '\'
    $rx = $null
    $pj = Get-PccNorm $Project; $pjPre = $pj + '\'
    $tk = @(foreach ($x in $Tokens) { if ($x) { $x.ToLowerInvariant() } })
    $ord = [System.StringComparison]::Ordinal
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($x in $procs) {
        $why = $null; $c = $x.Cwd; $cmd = $x.Cmd
        if ($c -and ($c -eq $p -or $c.StartsWith($pre, $ord))) { $why = Msg '工作目錄在這裡' 'working directory is here' }
        elseif ($x.Exe -and $x.Exe.StartsWith($pre, $ord)) { $why = Msg '執行檔在這裡' 'executable is here' }
        elseif ($cmd -and $cmd.Contains($p)) {
            if (-not $rx) { $rx = New-Object System.Text.RegularExpressions.Regex ([regex]::Escape($p) + '(?=$|[\\"''\s;])') }
            if ($rx.IsMatch($cmd)) { $why = Msg '命令列指向這裡' 'command line points here' }
        }
        if (-not $why -and $cmd) { foreach ($k in $tk) { if ($cmd.Contains($k)) { $why = Msg '命令列含這個 session' 'command line mentions this session'; break } } }
        if (-not $why -and $pj -and $c -and ($c -eq $pj -or $c.StartsWith($pjPre, $ord))) { $why = Msg '工作目錄在所屬專案' 'working directory is in the project' }
        if ($why) { $out.Add((Msg "$($x.Name)（PID $($x.Pid)）：$why" "$($x.Name) (PID $($x.Pid)): $why")) }
        if ($out.Count -ge 5) { break }
    }
    return $out.ToArray()
}

Write-Verbose ("[{0:N1}s] 走訪" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 走訪 ----
$minImage = [int64]$MinImageMB * 1MB; $minArchive = [int64]$MinArchiveMB * 1MB
$scans = New-Object System.Collections.Generic.List[object]
foreach ($w in $walkRoots) { $scans.Add([PccDevWalker]::Walk($w, $MaxDepth, $minImage, $minArchive, [string[]]$skip.ToArray(), [string[]]@($zone), [string[]]@($zoneExit), $Threads, [bool]$IncludeGitRepos)) }

# ---- 各類項目的說明 ----
$kindInfo = @{
    'rust-target'          = @{ Label = (Msg 'Rust 建置輸出（target）' 'Rust build output (target)'); Risk = 'A'
        Method = (Msg '在專案資料夾執行 cargo clean；或關閉 cargo、rust-analyzer 與 IDE 後刪除這個資料夾。下次建置會重新產生（第一次會比較久）。多個專案或 worktree 可設定共用的 CARGO_TARGET_DIR 避免重複佔用' 'Run cargo clean in the project folder, or close cargo, rust-analyzer and the IDE and delete the folder. The next build recreates it (the first build is slower). Several projects or worktrees can share one CARGO_TARGET_DIR to avoid duplicates')
        Check = @((Msg '沒有 cargo／rustc／rust-analyzer 或 IDE 正在使用這個專案' 'No cargo/rustc/rust-analyzer or IDE is using this project'), (Msg '這不是其他專案也在用的共用 CARGO_TARGET_DIR' 'It is not a CARGO_TARGET_DIR shared with other projects'), (Msg 'target\release 裡沒有你要保留、別處沒有的執行檔' 'target\release holds no executable you need that exists nowhere else')) }
    'node-modules'         = @{ Label = 'node_modules'; Risk = 'A'
        Method = (Msg '刪除資料夾，之後在專案資料夾依 lockfile 用 npm ci／pnpm install／yarn install 重建' 'Delete the folder; later rebuild it in the project folder with npm ci / pnpm install / yarn install according to the lockfile')
        Check = @((Msg '專案有 lockfile，重建出來的版本才會一樣（沒有 lockfile 時列為 B）' 'The project has a lockfile so the rebuild gets the same versions (category B without one)'), (Msg '沒有 dev server、建置或測試正在執行' 'No dev server, build or test is running'), (Msg '重建需要網路' 'Rebuilding needs network access')) }
    'python-venv'          = @{ Label = (Msg 'Python 虛擬環境' 'Python virtual environment'); Risk = 'B'
        Method = (Msg '確認不再需要後刪除資料夾。要保留套件清單，先在這個環境執行 pip freeze > requirements.txt，之後用 python -m venv 與 pip install -r requirements.txt 重建' 'Delete the folder once it is no longer needed. To keep the package list, run pip freeze > requirements.txt in this environment first; rebuild later with python -m venv and pip install -r requirements.txt')
        Check = @((Msg '專案有 requirements.txt／pyproject.toml／lock 檔，否則可能裝不回同樣的版本' 'The project has requirements.txt / pyproject.toml / a lock file; otherwise the same versions may not be restorable'), (Msg '沒有 Python 程式、Jupyter 或 IDE 正在使用這個環境' 'No Python program, Jupyter or IDE is using this environment')) }
    'pycache'              = @{ Label = '__pycache__'; Risk = 'A'; Method = (Msg '可以直接刪除，Python 執行時會自動重建' 'Safe to delete; Python recreates it when it runs'); Check = @((Msg '沒有 Python 程式正在執行這個專案' 'No Python program is running from this project')) }
    'py-tool-cache'        = @{ Label = (Msg 'pytest／mypy 快取' 'pytest/mypy cache'); Risk = 'A'; Method = (Msg '可以直接刪除，pytest／mypy 下次執行時自動重建' 'Safe to delete; pytest/mypy recreate it on the next run'); Check = @((Msg '沒有測試或型別檢查正在執行' 'No test or type check is running')) }
    'js-framework-cache'   = @{ Label = (Msg '前端框架建置快取（.next／.nuxt／.turbo）' 'Front-end build cache (.next/.nuxt/.turbo)'); Risk = 'A'; Method = (Msg '刪除後下次 build 或 dev 會重建（第一次比較慢）' 'Delete it; the next build or dev run recreates it (slower the first time)'); Check = @((Msg 'dev server 或建置沒有在執行' 'No dev server or build is running')) }
    'gradle-project-cache' = @{ Label = (Msg 'Gradle 專案快取（.gradle）' 'Gradle project cache (.gradle)'); Risk = 'A'; Method = (Msg '在專案執行 gradlew --stop（或 gradle --stop）後刪除；下次建置重建' 'Run gradlew --stop (or gradle --stop) in the project, then delete it; the next build recreates it'); Check = @((Msg 'Gradle daemon 與 IDE 沒有在使用這個專案' 'No Gradle daemon or IDE is using this project')) }
    'build-output'         = @{ Label = (Msg '建置輸出（build／dist）' 'Build output (build/dist)'); Risk = 'B'; Method = (Msg '確認裡面沒有要保留的發行檔或安裝檔後刪除，之後依專案的建置指令重新產生' 'Make sure it holds no release or installer you need, then delete it; rebuild with the project''s build command')
        Check = @((Msg '這是建置工具產生的輸出，不是手動放進去的檔案' 'It is generated build output, not files placed there by hand'), (Msg '要交付或已發佈的版本沒有只存在這裡' 'No delivered or published release exists only here')) }
    'cachedir-tag'         = @{ Label = (Msg '標記為快取的資料夾（CACHEDIR.TAG）' 'Folder marked as a cache (CACHEDIR.TAG)'); Risk = 'B'; Method = (Msg '產生它的工具把它標記成可重建的快取；先確認是哪個工具建立的，再用該工具的清除指令或關閉工具後刪除' 'The tool that created it marked it as a rebuildable cache; find out which tool it is, then use its clean command or delete it with the tool closed')
        Check = @((Msg '知道是哪個工具建立的，以及它是否正在使用' 'You know which tool created it and whether it is in use')) }
}

Write-Verbose ("[{0:N1}s] 建置產物" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 建置產物 ----
$hits = @(@($scans | ForEach-Object { $_.Hits }) | Sort-Object Path -Unique)
$items = New-Object System.Collections.Generic.List[object]
$small = @{}
$allForTotal = New-Object System.Collections.Generic.List[object]
$sizes = if ($hits.Count) { [PccDevWalker]::Measure([string[]]@($hits | ForEach-Object { $_.Path }), $recentCut, $Threads) } else { @() }
for ($hi = 0; $hi -lt $hits.Count; $hi++) {
    $h = $hits[$hi]; $s = $sizes[$hi]
    $info = $kindInfo[$h.Kind]
    # 所屬專案：上層資料夾。只靠資料夾本身判斷的 cargo target（例如共用的 CARGO_TARGET_DIR）與 CACHEDIR.TAG 沒有對應的專案
    $project = Split-Path $h.Path -Parent
    if ($h.Kind -eq 'cachedir-tag' -or ($h.Kind -eq 'rust-target' -and -not ($h.ParentFlags -band [PccDevWalker]::F_CARGO))) { $project = $null }
    $risk = $info.Risk
    if ($h.Kind -eq 'node-modules' -and -not ($h.ParentFlags -band [PccDevWalker]::F_LOCK)) { $risk = 'B' }
    $allForTotal.Add([pscustomobject]@{ Path = $h.Path; Bytes = [int64]$s.Bytes; Category = 'dev-build'; Risk = $risk; InUse = $false })
    if ($s.Bytes -lt $minItem) {
        if (-not $small.ContainsKey($h.Kind)) { $small[$h.Kind] = [pscustomobject]@{ Kind = $h.Kind; Label = $info.Label; Count = 0; Bytes = [int64]0 } }
        $small[$h.Kind].Count++; $small[$h.Kind].Bytes += [int64]$s.Bytes
        continue
    }
    $reasons = @(Get-PccUsers -Path $h.Path -Project $project)
    $recent = [int64]$s.RecentBytes -gt 0
    if ($recent) { $reasons += (Msg "最近 $RecentHours 小時內有寫入" "written in the last $RecentHours hours") }
    $allForTotal[$allForTotal.Count - 1].InUse = [bool]$reasons.Count
    $extra = [ordered]@{}
    if ($h.Kind -eq 'node-modules') { $extra.hasLockfile = [bool]($h.ParentFlags -band [PccDevWalker]::F_LOCK) }
    if ($h.Kind -eq 'python-venv') { $extra.projectHasRequirements = [bool]($h.ParentFlags -band ([PccDevWalker]::F_PYREQ -bor [PccDevWalker]::F_PYPROJ -bor [PccDevWalker]::F_SETUP)) }
    $items.Add([pscustomobject]@{
        Category = 'dev-build'; Kind = $h.Kind; Name = $info.Label; Path = $h.Path; Project = $project
        Bytes = [int64]$s.Bytes; Files = [int64]$s.Files; LastWrite = (Format-PccDate $s.NewestWrite)
        InUse = [bool]$reasons.Count; InUseReasons = @($reasons); Risk = $risk; Method = $info.Method; CheckBefore = @($info.Check); Extra = $extra
    })
}

Write-Verbose ("[{0:N1}s] AI 工具工作區" -f ((Get-Date) - $t0).TotalSeconds)
# ---- AI 工具工作區 ----
$imageExt = '.img', '.iso', '.vhd', '.vhdx', '.vmdk', '.qcow2', '.wim'
$archiveExt = '.zip', '.7z'
$extraBig = New-Object System.Collections.Generic.List[object]
function Add-PccBigFromWalk($w) {
    foreach ($f in $w.BigFiles) {
        $ext = [System.IO.Path]::GetExtension($f.Path).ToLowerInvariant()
        if ($imageExt -contains $ext -or ($archiveExt -contains $ext -and $f.Bytes -ge $minArchive)) { $extraBig.Add([pscustomobject]@{ Path = $f.Path; Bytes = [int64]$f.Bytes; LastWrite = $f.LastWrite }) }
    }
}
function Get-PccTopChildren($w, [string]$Parent, [int]$N = 5) {
    @($w.Buckets | Where-Object { -not $_.LooseFiles -and (Get-PccNorm $_.Parent) -eq (Get-PccNorm $Parent) } | Sort-Object Bytes -Descending | Select-Object -First $N | ForEach-Object { [pscustomobject]@{ Path = $_.Path; Bytes = [int64]$_.Bytes } })
}
$aiItems = New-Object System.Collections.Generic.List[object]
# Claude Code：Temp\claude\<專案雜湊>\<session id>；標題與專案從 ~\.claude\projects\<專案>\<session id>.jsonl 取得
$claudeProjects = if ($ClaudeProjectsDir) { $ClaudeProjectsDir } else { Join-Path $U '.claude\projects' }
$projDirs = @(if (Test-Path -LiteralPath $claudeProjects) { Get-ChildItem -LiteralPath $claudeProjects -Directory -Force -ErrorAction SilentlyContinue })
function Read-PccSessionMeta([string]$Jsonl) {
    # 逐行讀取，只取 customTitle（使用者命名）、aiTitle（自動標題）與第一個 cwd；不讀取或輸出對話內容
    $meta = @{ Title = ''; AiTitle = ''; Cwd = '' }
    try {
        $fs = New-Object System.IO.FileStream($Jsonl, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try {
            while ($null -ne ($ln = $sr.ReadLine())) {
                if ($ln.StartsWith('{"type":"custom-title"') -and $ln -match '"customTitle":"((?:[^"\\]|\\.)*)"') { $meta.Title = $Matches[1] }
                elseif ($ln.StartsWith('{"type":"ai-title"') -and $ln -match '"aiTitle":"((?:[^"\\]|\\.)*)"') { $meta.AiTitle = $Matches[1] }
                elseif (-not $meta.Cwd -and $ln.Contains('"cwd":"') -and $ln -match '"cwd":"((?:[^"\\]|\\.)*)"') { $meta.Cwd = $Matches[1] }
            }
        } finally { $sr.Dispose() }
    } catch { }
    foreach ($k in 'Title', 'AiTitle', 'Cwd') { if ($meta[$k]) { try { $meta[$k] = ('"' + $meta[$k] + '"' | ConvertFrom-Json) } catch { } } }
    $meta
}
if ($claudeTemp -and (Test-Path -LiteralPath $claudeTemp)) {
    foreach ($pd in @(Get-ChildItem -LiteralPath $claudeTemp -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
        foreach ($sd in @(Get-ChildItem -LiteralPath $pd.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
            $scratch = Join-Path $sd.FullName 'scratchpad'
            $w = Invoke-PccWalk -Root $sd.FullName -OlderThan $recentCut -MinBigBytes $minImage -Breakdown @($sd.FullName, $scratch) -Threads 4
            Add-PccBigFromWalk $w
            $sid = $sd.Name
            $jsonl = $null; foreach ($p in $projDirs) { $c = Join-Path $p.FullName "$sid.jsonl"; if (Test-Path -LiteralPath $c) { $jsonl = Get-Item -LiteralPath $c -Force; break } }
            $meta = if ($jsonl) { Read-PccSessionMeta $jsonl.FullName } else { @{ Title = ''; AiTitle = ''; Cwd = '' } }
            $title = if ($meta.Title) { $meta.Title } elseif ($meta.AiTitle) { $meta.AiTitle } else { '' }
            $reasons = @(Get-PccUsers -Path $sd.FullName -Tokens @($sid))
            if (($w.Bytes - $w.OldBytes) -gt 0) { $reasons += (Msg "暫存最近 $RecentHours 小時內有寫入" "temp written in the last $RecentHours hours") }
            if ($jsonl -and $jsonl.LastWriteTime -gt $recentCut) { $reasons += (Msg "對話紀錄最近 $RecentHours 小時內有更新" "transcript updated in the last $RecentHours hours") }
            $top = @(Get-PccTopChildren $w $scratch); if (-not $top.Count) { $top = @(Get-PccTopChildren $w $sd.FullName) }
            $it = [pscustomobject]@{
                Category = 'ai-workspace'; Kind = 'claude-session'; Name = $(if ($title) { "Claude Code: $title" } else { "Claude Code session $sid" }); Path = $sd.FullName; Project = $meta.Cwd
                Bytes = [int64]$w.Bytes; Files = [int64]$w.Files; LastWrite = (Format-PccDate $w.NewestWrite)
                InUse = [bool]$reasons.Count; InUseReasons = @($reasons); Risk = 'B'
                Method = (Msg '確認這個 session 已經結束、需要的成果已搬到專案或其他位置後，刪除這個 session 資料夾（不要刪整個 Temp\claude）' 'Once the session has ended and anything you need has been moved into the project or elsewhere, delete this session folder (not the whole Temp\claude)')
                CheckBefore = @((Msg 'Claude Code 沒有正在執行這個 session（包括背景任務與子代理）' 'Claude Code is not running this session (including background tasks and subagents)'), (Msg 'scratchpad 裡沒有還沒搬走的成果' 'Nothing in the scratchpad still needs to be kept'))
                Extra = [ordered]@{ sessionId = $sid; projectHash = $pd.Name; title = $title; transcript = $(if ($jsonl) { $jsonl.FullName } else { '' }); transcriptLastWrite = $(if ($jsonl) { Format-PccDate $jsonl.LastWriteTime } else { '' }); largestFolders = $top }
            }
            if ($w.Bytes -ge 1MB) { $aiItems.Add($it) }
            $allForTotal.Add([pscustomobject]@{ Path = $sd.FullName; Bytes = [int64]$w.Bytes; Category = 'ai-workspace'; Risk = 'B'; InUse = [bool]$reasons.Count })
        }
    }
}
# Codex：Documents\Codex\<日期>\<任務>
foreach ($cr in $codexRoots) {
    foreach ($dd in @(Get-ChildItem -LiteralPath $cr -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
        foreach ($td in @(Get-ChildItem -LiteralPath $dd.FullName -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
            $w = Invoke-PccWalk -Root $td.FullName -OlderThan $recentCut -MinBigBytes $minImage -Breakdown @($td.FullName) -Threads 4
            Add-PccBigFromWalk $w
            $reasons = @(Get-PccUsers -Path $td.FullName)
            if (($w.Bytes - $w.OldBytes) -gt 0) { $reasons += (Msg "最近 $RecentHours 小時內有寫入" "written in the last $RecentHours hours") }
            $it = [pscustomobject]@{
                Category = 'ai-workspace'; Kind = 'codex-task'; Name = "Codex: $($dd.Name)\$($td.Name)"; Path = $td.FullName; Project = ''
                Bytes = [int64]$w.Bytes; Files = [int64]$w.Files; LastWrite = (Format-PccDate $w.NewestWrite)
                InUse = [bool]$reasons.Count; InUseReasons = @($reasons); Risk = 'B'
                Method = (Msg '確認任務已完成、outputs 裡要保留的成果已搬走後，刪除這個任務資料夾；work 底下的大型映像通常是中間產物' 'Once the task is finished and anything you need from outputs has been moved, delete this task folder; large images under work are usually intermediate files')
                CheckBefore = @((Msg 'Codex 沒有正在執行這個任務' 'Codex is not running this task'), (Msg 'outputs 裡沒有還沒搬走的成果' 'Nothing in outputs still needs to be kept'))
                Extra = [ordered]@{ largestFolders = @(Get-PccTopChildren $w $td.FullName) }
            }
            if ($w.Bytes -ge 1MB) { $aiItems.Add($it) }
            $allForTotal.Add([pscustomobject]@{ Path = $td.FullName; Bytes = [int64]$w.Bytes; Category = 'ai-workspace'; Risk = 'B'; InUse = [bool]$reasons.Count })
        }
    }
}
# AI 桌面程式（Microsoft Store 版）的 Electron 快取：只列實際存在的資料夾（在 Packages\<程式>\LocalCache 內找 Cache、Code Cache、GPUCache 等，最多往下 4 層）。
# AppData\Roaming、AppData\Local 裡的同名快取由 scan-app-data.ps1 依名稱找出（它不進入 Packages），這裡不重複列。
$electronNames = 'Cache', 'Code Cache', 'GPUCache', 'DawnGraphiteCache', 'DawnWebGPUCache', 'CachedData'
$pkgRoot = Join-Path $env:LOCALAPPDATA 'Packages'
$appRoots = @(
    @{ App = 'Claude'; Procs = @('claude'); Dirs = @(Get-ChildItem -LiteralPath $pkgRoot -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache' }) },
    @{ App = 'ChatGPT'; Procs = @('ChatGPT'); Dirs = @(Get-ChildItem -LiteralPath $pkgRoot -Directory -Filter 'OpenAI.ChatGPT*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache' }) },
    @{ App = 'Codex'; Procs = @('Codex'); Dirs = @(Get-ChildItem -LiteralPath $pkgRoot -Directory -Filter 'OpenAI.Codex_*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache' }) }
)
foreach ($a in $(if ($SkipAppCaches) { @() } else { $appRoots })) {
    foreach ($root in @($a.Dirs | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })) {
        $queue = New-Object System.Collections.Generic.Queue[object]; $queue.Enqueue(@($root, 0))
        while ($queue.Count) {
            $q = $queue.Dequeue()
            foreach ($c in @(Get-ChildItem -LiteralPath $q[0] -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-PccReparsePoint $_) })) {
                if ($electronNames -contains $c.Name) {
                    $w = Invoke-PccWalk -Root $c.FullName -Threads 2
                    if ($w.Bytes -lt 50MB) { continue }
                    $running = @(Get-PccRunningProcesses $a.Procs)
                    $it = [pscustomobject]@{
                        Category = 'ai-workspace'; Kind = 'ai-app-cache'; Name = (Msg "$($a.App) 快取（$($c.Name)）" "$($a.App) cache ($($c.Name))"); Path = $c.FullName; Project = ''
                        Bytes = [int64]$w.Bytes; Files = [int64]$w.Files; LastWrite = (Format-PccDate $w.NewestWrite)
                        InUse = [bool]$running.Count; InUseReasons = @($running | ForEach-Object { Msg "$_ 正在執行" "$_ is running" }); Risk = 'A'
                        Method = (Msg "關閉 $($a.App) 後刪除這個快取資料夾的內容；程式下次開啟會重建" "Close $($a.App), then delete the contents of this cache folder; the app rebuilds it next time")
                        CheckBefore = @((Msg "$($a.App) 已完全關閉（包括系統匣）" "$($a.App) is fully closed (including the system tray)"))
                        Extra = [ordered]@{ app = $a.App }
                    }
                    $aiItems.Add($it)
                    $allForTotal.Add([pscustomobject]@{ Path = $c.FullName; Bytes = [int64]$w.Bytes; Category = 'ai-workspace'; Risk = 'A'; InUse = [bool]$running.Count })
                } elseif ($q[1] -lt 3) { $queue.Enqueue(@($c.FullName, $q[1] + 1)) }
            }
        }
    }
}
foreach ($i in $aiItems) { $items.Add($i) }

Write-Verbose ("[{0:N1}s] 大型映像與封存" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 大型映像與封存 ----
# 正在使用的虛擬磁碟：WSL 發行版、Docker、Hyper-V 預設位置、目前掛載中的虛擬磁碟、被其他程式獨占的檔案
$wslDisks = @{}
foreach ($k in @(Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue)) {
    $bp = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue)
    if ($bp -and $bp.BasePath) {
        # BasePath 可能是 junction（例如搬到其他磁碟後留下的連結），實際位置也要排除
        $base = $bp.BasePath -replace '^\\\\\?\\', ''
        $vhd = if ($bp.VhdFileName) { $bp.VhdFileName } else { 'ext4.vhdx' }
        foreach ($b in @($base, (Resolve-PccRealPath $base)) | Where-Object { $_ }) { $wslDisks[(Get-PccNorm (Join-Path $b $vhd))] = "$($bp.DistributionName)" }
    }
}
$attached = @{}
try { foreach ($d in @(Get-CimInstance -Namespace 'root\Microsoft\Windows\Storage' -ClassName MSFT_Disk -ErrorAction Stop)) { if ($d.Location -and $d.Location -match '\.(vhdx?|iso)$') { $attached[(Get-PccNorm $d.Location)] = $true } } } catch { }
$bigFiles = @(@($scans | ForEach-Object { $_.Files } | ForEach-Object { [pscustomobject]@{ Path = $_.Path; Bytes = [int64]$_.Bytes; LastWrite = $_.LastWrite } }) + $extraBig.ToArray()) | Sort-Object { Get-PccNorm $_.Path } -Unique
$images = New-Object System.Collections.Generic.List[object]
$excluded = New-Object System.Collections.Generic.List[object]
foreach ($f in $bigFiles) {
    $np = Get-PccNorm $f.Path
    $ext = [System.IO.Path]::GetExtension($f.Path).ToLowerInvariant()
    $alloc = [PccDevNative]::Allocated($f.Path); if ($alloc -lt 0) { $alloc = $f.Bytes }
    $reason = $null
    if ($wslDisks.ContainsKey($np)) { $reason = Msg "WSL 發行版「$($wslDisks[$np])」的虛擬磁碟（要縮小請見 cleanup-catalog 的 WSL 項目）" "virtual disk of WSL distribution ""$($wslDisks[$np])"" (to shrink it see the WSL entry in cleanup-catalog)" }
    elseif ($np -match '\\docker\\' -and $ext -in '.vhdx', '.vhd') { $reason = Msg 'Docker Desktop 的虛擬磁碟（用 Docker 的清理功能處理）' 'Docker Desktop virtual disk (use Docker''s own cleanup)' }
    elseif ($np -match '\\programdata\\microsoft\\windows\\virtual hard disks\\') { $reason = Msg 'Hyper-V 虛擬機的磁碟（用 Hyper-V 管理員處理）' 'Hyper-V VM disk (manage it in Hyper-V Manager)' }
    elseif ($np -match '\\programdata\\microsoft\\windows\\containers\\') { $reason = Msg 'Windows 容器／沙箱的磁碟（由 Windows 管理）' 'Windows container / Sandbox disk (managed by Windows)' }
    elseif ($np -match '\\swap\.vhdx$') { $reason = Msg 'WSL 2 的交換檔（WSL 執行時自動建立與管理）' 'WSL 2 swap file (created and managed by WSL)' }
    elseif ($np -match '\\claude\\vm_bundles\\') { $reason = Msg 'Claude 桌面版的虛擬機映像（由 Claude 管理，不要手動刪除）' 'Claude desktop app VM image (managed by Claude; do not delete by hand)' }
    elseif ($attached.ContainsKey($np)) { $reason = Msg '目前掛載中的虛擬磁碟' 'virtual disk currently attached' }
    elseif ($ext -in '.vhdx', '.vhd', '.vmdk', '.qcow2' -and [PccDevNative]::LockState($f.Path) -eq 1) { $reason = Msg '被其他程式獨占開啟（虛擬機或系統正在使用）' 'opened exclusively by another program (a VM or the system is using it)' }
    if ($reason) { $excluded.Add([pscustomobject]@{ Path = $f.Path; Bytes = [int64]$f.Bytes; AllocatedBytes = [int64]$alloc; Reason = $reason }); continue }
    $reasons = @(Get-PccUsers -Path $f.Path)
    if ($f.LastWrite -gt $recentCut) { $reasons += (Msg "最近 $RecentHours 小時內有寫入" "written in the last $RecentHours hours") }
    $sparse = [bool]((Get-Item -LiteralPath $f.Path -Force -ErrorAction SilentlyContinue).Attributes -band [System.IO.FileAttributes]::SparseFile)
    $isArchive = $archiveExt -contains $ext
    $it = [pscustomobject]@{
        Category = 'image'; Kind = $(if ($isArchive) { 'archive' } else { 'disk-image' }); Name = $(if ($isArchive) { Msg "大型封存（$ext）" "Large archive ($ext)" } else { Msg "映像檔（$ext）" "Disk image ($ext)" }); Path = $f.Path; Project = ''
        Bytes = [int64]$alloc; Files = 1; LastWrite = (Format-PccDate $f.LastWrite)
        InUse = [bool]$reasons.Count; InUseReasons = @($reasons); Risk = 'B'
        Method = $(if ($ext -in '.vhdx', '.vhd', '.vmdk', '.qcow2') { Msg '若是虛擬機的磁碟，先在虛擬機軟體確認已不需要並從那裡刪除；單獨的映像確認不再需要後刪除，或搬到外接硬碟' 'If it belongs to a VM, confirm in the VM software that it is no longer needed and delete it there; a standalone image can be deleted once no longer needed, or moved to an external drive' } else { Msg '確認不再需要（或可以重新下載、已有備份）後刪除，或搬到外接硬碟' 'Delete it once it is no longer needed (or can be downloaded again or is backed up), or move it to an external drive' })
        CheckBefore = @((Msg '沒有虛擬機、燒錄或掛載工具正在使用' 'No VM, flashing or mounting tool is using it'), (Msg '這不是唯一的一份（例如自己做的備份映像）' 'It is not the only copy (for example a backup image you made)'))
        Extra = [ordered]@{ nominalBytes = [int64]$f.Bytes; allocatedBytes = [int64]$alloc; sparse = $sparse }
    }
    $images.Add($it); $items.Add($it)
    $allForTotal.Add([pscustomobject]@{ Path = $f.Path; Bytes = [int64]$alloc; Category = 'image'; Risk = 'B'; InUse = [bool]$reasons.Count })
}

Write-Verbose ("[{0:N1}s] 合計" -f ((Get-Date) - $t0).TotalSeconds)
# ---- 合計（巢狀項目只算外層，例如 Codex 任務裡的映像） ----
$counted = New-Object 'System.Collections.Generic.HashSet[string]'
$distinct = New-Object System.Collections.Generic.List[object]
foreach ($x in ($allForTotal | Sort-Object { (Get-PccNorm $_.Path).Length })) {
    $n = Get-PccNorm $x.Path; $p = $n; $inside = $false
    while ($p -match '\\') { $p = $p.Substring(0, $p.LastIndexOf('\')); if ($counted.Contains($p)) { $inside = $true; break } }
    if ($inside -or -not $counted.Add($n)) { continue }
    $distinct.Add($x)
}
function Get-PccSum($rows) { $s = [int64]0; foreach ($r in $rows) { $s += [int64]$r.Bytes }; $s }
$catNames = [ordered]@{ 'dev-build' = (Msg '開發建置產物（git 專案外）' 'Build artifacts (outside git repos)'); 'ai-workspace' = (Msg 'AI 工具工作區' 'AI tool workspaces'); 'image' = (Msg '大型映像與封存' 'Large images and archives') }
$byCat = [ordered]@{}; foreach ($k in $catNames.Keys) { $rows = @($distinct | Where-Object Category -eq $k); $byCat[$k] = [ordered]@{ bytes = (Get-PccSum $rows); count = @($allForTotal | Where-Object Category -eq $k).Count } }
$byRisk = [ordered]@{}; foreach ($r in 'A', 'B', 'C') { $byRisk[$r] = Get-PccSum @($distinct | Where-Object Risk -eq $r) }
$inUseRows = @($distinct | Where-Object InUse)

$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    roots = @($walkRoots); maxDepth = $MaxDepth; recentHours = $RecentHours; minImageMB = $MinImageMB; minArchiveMB = $MinArchiveMB; minItemMB = $MinItemMB
    isAdmin = (Test-PccIsAdmin)
    durationSeconds = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    totals = [ordered]@{ bytes = (Get-PccSum $distinct); byCategory = $byCat; byRisk = $byRisk; inUseBytes = (Get-PccSum $inUseRows); inUseCount = $inUseRows.Count }
    items = @($items | Sort-Object Bytes -Descending)
    smallItems = @($small.Values | Sort-Object Bytes -Descending)
    excludedImages = $excluded.ToArray()
    walk = @($scans | ForEach-Object { [ordered]@{ root = $_.Root; seconds = [math]::Round($_.Seconds, 1); dirs = $_.Dirs; unreadableDirs = $_.Errors; skippedLinks = $_.SkippedLinks; depthLimitedDirs = $_.DepthLimited; toolManagedSkipped = $_.ToolZoneSkipped; inGitRepoSkipped = $_.InGitRepoSkipped; unreadableSamples = @($_.DeniedSamples) } })
    includeGitRepos = [bool]$IncludeGitRepos
    inGitRepoSkipped = [int64](Get-PccSum @($scans | ForEach-Object { [pscustomobject]@{ Bytes = $_.InGitRepoSkipped } }))
    processesWithReadableCwd = $cwdReadable
    notes = @(
        (Msg '全部只讀取：沒有刪除、搬移或修改任何檔案，也沒有執行 npm、cargo、git 等工具。' 'Read-only: nothing was deleted, moved or changed, and no npm, cargo, git or similar tool was run.'),
        (Msg '合計只算最外層的項目（例如 Codex 任務裡的映像不重複相加）。' 'Totals count only the outermost items (an image inside a Codex task is not added twice).'),
        (Msg 'git 專案與 worktree 裡的建置產物（inGitRepoSkipped 是略過的數量）與 worktree 本身由 scan-git-projects.ps1 判斷，這裡不列出。' 'Build artifacts inside git repositories and worktrees (inGitRepoSkipped is how many were skipped), and the worktrees themselves, are judged by scan-git-projects.ps1 and not listed here.'),
        (Msg 'AppData、.vscode、.cargo、site-packages、Python 安裝與 conda 環境等程式自己管理的位置裡的 node_modules、venv、__pycache__ 是程式的一部分，不列出。' 'node_modules, venvs and __pycache__ inside locations managed by programs (AppData, .vscode, .cargo, site-packages, Python installs, conda environments, ...) are part of those programs and are not listed.'),
        (Msg '「使用中」是根據程序的工作目錄、執行檔、命令列與最近的寫入時間推測；讀不到工作目錄的程序（其他使用者、32 位元、受保護程序）不會被偵測到。' '"In use" is inferred from process working directories, executables, command lines and recent writes; processes whose working directory cannot be read (other users, 32-bit, protected) are not detected.'),
        (Msg 'Data Deduplication（重複資料刪除）磁碟區上的大小是邏輯大小，會高估實際佔用。' 'Sizes on Data Deduplication volumes are logical sizes and overstate actual usage.')
    )
}
Save-PccJson $result (Join-Path $SessionDir 'dev-artifacts.json')

# ---- 文字輸出：總計放最前面，控制在約 5000 字內（桌面版只把前 6000 字交給模型） ----
$lines = New-Object System.Collections.Generic.List[string]
$budget = 4800; $used = 0; $omitted = 0
function Add-PccLine([string]$s, [switch]$Force) {
    if (-not $Force -and ($script:used + $s.Length + 1) -gt $script:budget) { $script:omitted++; return }
    $lines.Add($s); $script:used += $s.Length + 1
}
$sep = Msg '｜' ' | '
Add-PccLine (Msg "開發產物與 AI 工作區合計：$(Format-PccSize $result.totals.bytes)（不重複計算），耗時 $($result.durationSeconds) 秒" "Build artifacts and AI workspaces total: $(Format-PccSize $result.totals.bytes) (no double counting), took $($result.durationSeconds) s") -Force
Add-PccLine ('  ' + ((@($catNames.Keys | ForEach-Object { (Msg "$($catNames[$_]) $(Format-PccSize $byCat[$_].bytes)（$($byCat[$_].count) 項）" "$($catNames[$_]) $(Format-PccSize $byCat[$_].bytes) ($($byCat[$_].count))") })) -join $sep)) -Force
Add-PccLine ('  ' + (Msg "風險 A $(Format-PccSize $byRisk.A)$sep B $(Format-PccSize $byRisk.B)；看起來正在使用 $($inUseRows.Count) 項 $(Format-PccSize $result.totals.inUseBytes)（不能動，要先問使用者）" "Risk A $(Format-PccSize $byRisk.A)$sep B $(Format-PccSize $byRisk.B); looks in use: $($inUseRows.Count) items, $(Format-PccSize $result.totals.inUseBytes) (do not touch; ask the user first)")) -Force
foreach ($s in $result.walk) { Add-PccLine ('  ' + (Msg "$($s.root)：$($s.seconds) 秒，$($s.dirs) 個資料夾，讀不到 $($s.unreadableDirs) 個，超過深度未進入 $($s.depthLimitedDirs) 個" "$($s.root): $($s.seconds) s, $($s.dirs) folders, $($s.unreadableDirs) unreadable, $($s.depthLimitedDirs) beyond depth")) -Force }
if ($result.inGitRepoSkipped) { Add-PccLine ('  ' + (Msg "git 專案裡的建置產物 $($result.inGitRepoSkipped) 個未列出（由 scan-git-projects.ps1 判斷）" "$($result.inGitRepoSkipped) build artifacts inside git repositories not listed (scan-git-projects.ps1 judges them)")) -Force }
$inUseMark = Msg '［使用中］' '[IN USE]'
foreach ($k in $catNames.Keys) {
    $rows = @($result.items | Where-Object Category -eq $k)
    if (-not $rows.Count) { continue }
    Add-PccLine ''
    Add-PccLine (Msg "[$($catNames[$k])] 前 $([math]::Min(12, $rows.Count)) 大（共 $($rows.Count) 項）" "[$($catNames[$k])] top $([math]::Min(12, $rows.Count)) of $($rows.Count)")
    foreach ($r in ($rows | Select-Object -First 12)) {
        $note = @()
        if ($r.Kind -eq 'disk-image' -or $r.Kind -eq 'archive') { if ($r.Extra.nominalBytes -ne $r.Extra.allocatedBytes) { $note += (Msg "名目 $(Format-PccSize $r.Extra.nominalBytes)" "nominal $(Format-PccSize $r.Extra.nominalBytes)") } }
        elseif ($r.Kind -ne 'ai-app-cache') { $note += $r.Name }
        if ($r.InUse) { $note = @($inUseMark + ($r.InUseReasons -join '; ')) + $note }
        Add-PccLine ("  {0,10}  {1}  {2}  {3}  {4}" -f (Format-PccSize $r.Bytes), $r.Risk, $r.LastWrite, $r.Path, ($note -join (Msg '；' '; ')))
    }
}
if ($result.smallItems.Count) { Add-PccLine ''; Add-PccLine ((Msg "小於 $MinItemMB MB 未逐項列出：" "Not listed individually (under $MinItemMB MB): ") + ((@($result.smallItems | ForEach-Object { "$($_.Label) $($_.Count) / $(Format-PccSize $_.Bytes)" })) -join $sep)) }
if ($excluded.Count) { Add-PccLine ''; Add-PccLine (Msg "排除的虛擬磁碟（正在使用或由程式管理，不要手動刪除）：$($excluded.Count) 個，$(Format-PccSize (Get-PccSum $excluded))" "Excluded virtual disks (in use or managed by a program; do not delete by hand):$($excluded.Count), $(Format-PccSize (Get-PccSum $excluded))"); foreach ($e in ($excluded | Select-Object -First 5)) { Add-PccLine ("  {0,10}  {1}  {2}" -f (Format-PccSize $e.Bytes), $e.Path, $e.Reason) } }
Add-PccLine ''
Add-PccLine (Msg '每一項的建議做法與「刪除前要先確認的事」在 dev-artifacts.json 的 Method、CheckBefore。這些項目桌面版不會自動清理。' 'The suggested method and checklist for each item are in Method and CheckBefore in dev-artifacts.json. The desktop app never cleans these automatically.') -Force
if ($omitted) { $lines.Add((Msg "…另有 $omitted 行未顯示，完整清單見 dev-artifacts.json" "...$omitted more lines not shown; see dev-artifacts.json for the full list")) }
$lines
$global:LASTEXITCODE = 0
