# 唯讀：找出記憶體（尤其是「已認可」commit）被誰吃掉。產生 memory.json，內含排序過的 findings。
# 不會結束任何程序、不會改任何設定、不寫入使用者資料；只寫工作階段資料夾的 memory.json。
# -SampleSeconds：洩漏偵測的取樣期間（秒），期間取樣 3 次；0 表示不取樣（health-check 用這個模式，避免變慢）。
param(
    [Parameter(Mandatory)][string]$SessionDir,
    [int]$SampleSeconds = 30,
    [int]$Top = 12,
    [int]$CounterTimeoutSeconds = 20,
    [ValidateSet('zh-TW', 'en')][string]$Lang
)
. "$PSScriptRoot\common.ps1"
$SessionDir = Get-PccSessionDir $SessionDir
$started = Get-Date
$timings = [ordered]@{}
function Set-PccMark([string]$n) { $timings[$n] = [math]::Round(((Get-Date) - $started).TotalSeconds, 1) }
$sep = Msg '、' ', '
$areaMem = Msg '記憶體' 'Memory'

# ---- Standby／Modified 來自效能資料類別。第一次查詢可能要數十秒（WMI 效能提供者冷啟動），所以在背景先開始查，最後再收結果 ----
$counterPs = [powershell]::Create()
[void]$counterPs.AddScript({ Get-CimInstance Win32_PerfRawData_PerfOS_Memory -ErrorAction Stop | Select-Object StandbyCacheNormalPriorityBytes, StandbyCacheReserveBytes, StandbyCacheCoreBytes, ModifiedPageListBytes, FreeAndZeroPageListBytes })
$counterAsync = $counterPs.BeginInvoke()

# ---- 系統層：GetPerformanceInfo（不需要管理員、與系統語言無關） ----
# 程序樹、彙總、孤兒與取樣比較都在 C# 做：PowerShell 5.1 逐筆處理數百個程序很慢，記憶體吃緊時（正是要用這支腳本的時候）會拖到數十秒以上
if (-not ('PccMemCore' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Collections.Generic;
using System.Text.RegularExpressions;
public static class PccMemInfo {
    [StructLayout(LayoutKind.Sequential)]
    struct PerfInfo {
        public uint cb; public UIntPtr CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable, SystemCache, KernelTotal, KernelPaged, KernelNonpaged, PageSize;
        public uint HandleCount, ProcessCount, ThreadCount;
    }
    [DllImport("psapi.dll", SetLastError = true)]
    static extern bool GetPerformanceInfo(out PerfInfo info, uint cb);
    // 回傳位元組：已認可、認可上限、認可尖峰、實體總量、實體可用、系統快取、分頁集區、非分頁集區
    public static long[] Get() {
        PerfInfo p;
        if (!GetPerformanceInfo(out p, (uint)Marshal.SizeOf(typeof(PerfInfo)))) return null;
        long ps = (long)p.PageSize.ToUInt64();
        return new long[] {
            (long)p.CommitTotal.ToUInt64() * ps, (long)p.CommitLimit.ToUInt64() * ps, (long)p.CommitPeak.ToUInt64() * ps,
            (long)p.PhysicalTotal.ToUInt64() * ps, (long)p.PhysicalAvailable.ToUInt64() * ps, (long)p.SystemCache.ToUInt64() * ps,
            (long)p.KernelPaged.ToUInt64() * ps, (long)p.KernelNonpaged.ToUInt64() * ps };
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetShortPathName(string longPath, System.Text.StringBuilder shortPath, uint size);
    // 8.3 短檔名形式（例如 C:\Users\ABCDEF~1），用來遮蔽命令列中的使用者資料夾；取不到時回傳 null
    public static string ShortPath(string path) {
        var sb = new System.Text.StringBuilder(1024);
        uint n = GetShortPathName(path, sb, (uint)sb.Capacity);
        return (n > 0 && n < sb.Capacity) ? sb.ToString() : null;
    }
}
public class PccProc {
    public int Pid, Ppid, Session; public string Name, Cmd, Path; public DateTime? Start;
    public long Private, WS, Handles, Threads;
    public PccProc Parent; public PccProc Root;
}
public class PccAgg { public string Name; public int Count; public long PrivateBytes, WorkingSetBytes, Handles, Threads; }
public class PccGroup {
    public PccProc Root; public bool System, Browser, Agent, DevServer, ContainsSelf;
    public int Processes; public long PrivateBytes, WorkingSetBytes, Handles, Threads;
    public List<PccAgg> Breakdown = new List<PccAgg>(); public List<PccAgg> Kinds = new List<PccAgg>();
}
public class PccOrphan { public PccProc Proc; public int SubtreeProcesses; public long SubtreePrivateBytes; public string Text; }
public class PccGrowth { public int Pid; public string Name; public long Private, PrivateGrowth, Handles, HandleGrowth; public bool PrivateGrowing, HandlesGrowing; }
public class PccSnap { public DateTime Time; public Dictionary<int, long[]> Data = new Dictionary<int, long[]>(); public Dictionary<int, string> Names = new Dictionary<int, string>(); }
public class PccMemCore {
    public List<PccProc> Procs = new List<PccProc>();
    public List<PccGroup> Groups = new List<PccGroup>();
    public List<PccAgg> ByName = new List<PccAgg>();
    public List<PccOrphan> Orphans = new List<PccOrphan>();
    public Dictionary<int, PccProc> ByPid = new Dictionary<int, PccProc>();
    public long SumPrivate;

    // 用反射讀 CimInstance 的屬性：不直接參考 Microsoft.Management.Infrastructure，PowerShell 5.1 與 7 的 Add-Type 預設參考才能共用
    static System.Reflection.PropertyInfo propsInfo, itemInfo, valueInfo;
    static object P(object c, string n) {
        if (propsInfo == null) propsInfo = c.GetType().GetProperty("CimInstanceProperties");
        object props = propsInfo.GetValue(c, null); if (props == null) return null;
        if (itemInfo == null) itemInfo = props.GetType().GetProperty("Item", new Type[] { typeof(string) });
        object prop = itemInfo.GetValue(props, new object[] { n }); if (prop == null) return null;
        if (valueInfo == null) valueInfo = prop.GetType().GetProperty("Value");
        return valueInfo.GetValue(prop, null);
    }
    static long L(object o) { if (o == null) return 0; try { return Convert.ToInt64(o); } catch { return 0; } }
    static void Add(Dictionary<string, PccAgg> t, string key, string name, PccProc x) {
        PccAgg a; if (!t.TryGetValue(key, out a)) { a = new PccAgg(); a.Name = name; t[key] = a; }
        a.Count++; a.PrivateBytes += x.Private; a.WorkingSetBytes += x.WS; a.Handles += x.Handles; a.Threads += x.Threads;
    }
    static List<PccAgg> Sorted(Dictionary<string, PccAgg> t, int max) {
        var l = new List<PccAgg>(t.Values); l.Sort((a, b) => b.PrivateBytes.CompareTo(a.PrivateBytes));
        if (max > 0 && l.Count > max) l.RemoveRange(max, l.Count - max); return l;
    }
    public List<PccProc> Find(string pattern) {
        var r = new Regex(pattern, RegexOptions.IgnoreCase); var l = new List<PccProc>();
        foreach (var p in Procs) if (r.IsMatch(p.Name)) l.Add(p); return l;
    }

    public static PccMemCore Analyze(object[] items, int self, string[] stop, string[] shell, string[] orphanNames, string[] browsers, string[] interp, string agentPattern, string devPattern) {
        var core = new PccMemCore();
        var cmp = StringComparer.OrdinalIgnoreCase;
        var st = new HashSet<string>(stop, cmp); var sh = new HashSet<string>(shell, cmp); var on = new HashSet<string>(orphanNames, cmp);
        var br = new HashSet<string>(browsers, cmp); var ip = new HashSet<string>(interp, cmp);
        var agent = new Regex(agentPattern, RegexOptions.IgnoreCase); var dev = new Regex(devPattern, RegexOptions.IgnoreCase);
        var ext = new Regex("--extension-process"); var type = new Regex("--type=([\\w-]+)"); var ff = new Regex("-contentproc\\b.*\\b(tab|gpu|socket|rdd|utility)\\s*$");
        foreach (object o in items) {
            object b = o is System.Management.Automation.PSObject ? ((System.Management.Automation.PSObject)o).BaseObject : o;
            object c = b; if (c == null || c.GetType().GetProperty("CimInstanceProperties") == null) continue;
            var p = new PccProc();
            p.Pid = (int)L(P(c, "ProcessId")); p.Ppid = (int)L(P(c, "ParentProcessId")); p.Session = (int)L(P(c, "SessionId"));
            p.Name = Convert.ToString(P(c, "Name")) ?? ""; p.Cmd = Convert.ToString(P(c, "CommandLine")) ?? ""; p.Path = Convert.ToString(P(c, "ExecutablePath")) ?? "";
            object d = P(c, "CreationDate"); if (d is DateTime) p.Start = (DateTime)d;
            p.Private = L(P(c, "PrivatePageCount")); p.WS = L(P(c, "WorkingSetSize")); p.Handles = L(P(c, "HandleCount")); p.Threads = L(P(c, "ThreadCount"));
            core.Procs.Add(p); core.ByPid[p.Pid] = p; core.SumPrivate += p.Private;
        }
        // 父程序：已結束、或 PID 被重新使用（父程序比子程序晚啟動）時為 null
        var children = new Dictionary<int, List<PccProc>>();
        foreach (var p in core.Procs) {
            PccProc q;
            if (p.Ppid != 0 && p.Ppid != p.Pid && core.ByPid.TryGetValue(p.Ppid, out q) && !(q.Start.HasValue && p.Start.HasValue && q.Start.Value > p.Start.Value)) {
                p.Parent = q;
                List<PccProc> l; if (!children.TryGetValue(q.Pid, out l)) { l = new List<PccProc>(); children[q.Pid] = l; } l.Add(p);
            }
        }
        // 根應用：往上找到系統層程序前，最上層的「非 shell」程序；整條鏈都是 shell 時取最上層
        foreach (var p in core.Procs) {
            // vmmem／vmmemWSL 是虛擬機的記憶體程序，自成一個應用（否則會被歸到 vmwp → vmcompute 服務底下）
            if (st.Contains(p.Name) || p.Name.StartsWith("vmmem", StringComparison.OrdinalIgnoreCase)) { p.Root = p; continue; }
            PccProc cur = p, top = p, topNonShell = null; int depth = 0;
            while (cur != null && depth < 64 && !st.Contains(cur.Name)) {
                top = cur; if (!sh.Contains(cur.Name)) topNonShell = cur;
                cur = cur.Parent; depth++;
            }
            p.Root = topNonShell ?? top;
        }
        var groups = new Dictionary<string, PccGroup>(); var bd = new Dictionary<string, Dictionary<string, PccAgg>>(); var kd = new Dictionary<string, Dictionary<string, PccAgg>>();
        var names = new Dictionary<string, PccAgg>();
        foreach (var p in core.Procs) {
            Add(names, p.Name.ToLowerInvariant(), p.Name, p);
            var r = p.Root; bool sys = st.Contains(r.Name);
            string key = sys ? "sys:" + r.Name.ToLowerInvariant() : r.Pid.ToString();
            PccGroup g;
            if (!groups.TryGetValue(key, out g)) {
                g = new PccGroup(); g.Root = r; g.System = sys; g.Browser = br.Contains(r.Name);
                groups[key] = g; bd[key] = new Dictionary<string, PccAgg>(); kd[key] = new Dictionary<string, PccAgg>();
            }
            g.Processes++; g.PrivateBytes += p.Private; g.WorkingSetBytes += p.WS; g.Handles += p.Handles; g.Threads += p.Threads;
            if (p.Pid == self) g.ContainsSelf = true;
            Add(bd[key], p.Name.ToLowerInvariant(), p.Name, p);
            // Chromium／Electron 以 --type= 區分子程序；擴充功能是帶 --extension-process 的 renderer；Firefox 用 -contentproc
            string k = null;
            if (ext.IsMatch(p.Cmd)) k = "extension";
            else { var m = type.Match(p.Cmd); if (m.Success) k = m.Groups[1].Value; else { m = ff.Match(p.Cmd); if (m.Success) k = m.Groups[1].Value; } }
            if (k != null) Add(kd[key], k, k, p);
            if (!sys && !g.Browser) {
                if (!g.Agent && (agent.IsMatch(p.Name + " " + p.Path) || (ip.Contains(p.Name) && agent.IsMatch(p.Cmd)))) g.Agent = true;
                // 程式名稱也一併比對：cargo、rustc、python、node 等開發工具自己成為根程序時（包裝的 shell 已結束）也要標出來
                if (!g.DevServer && dev.IsMatch(p.Name + " " + p.Path + " " + p.Cmd)) g.DevServer = true;
            }
        }
        foreach (var kv in groups) { kv.Value.Breakdown = Sorted(bd[kv.Key], 6); kv.Value.Kinds = Sorted(kd[kv.Key], 6); core.Groups.Add(kv.Value); }
        core.Groups.Sort((a, b) => b.PrivateBytes.CompareTo(a.PrivateBytes));
        core.ByName = Sorted(names, 0);
        // 孤兒：名單內的程序，父程序已結束
        foreach (var p in core.Procs) {
            if (p.Pid == self || p.Ppid == 0 || p.Parent != null || !on.Contains(p.Name)) continue;
            var o = new PccOrphan(); o.Proc = p;
            var sb = new System.Text.StringBuilder(); var stack = new Stack<PccProc>(); var seen = new HashSet<int>(); stack.Push(p);
            while (stack.Count > 0) {
                var x = stack.Pop(); if (!seen.Add(x.Pid)) continue;
                o.SubtreeProcesses++; o.SubtreePrivateBytes += x.Private;
                if (sb.Length < 20000) sb.Append(x.Path).Append(' ').Append(x.Cmd).Append('\n');
                List<PccProc> l; if (children.TryGetValue(x.Pid, out l)) foreach (var y in l) stack.Push(y);
            }
            o.Text = sb.ToString(); core.Orphans.Add(o);
        }
        core.Orphans.Sort((a, b) => b.SubtreePrivateBytes.CompareTo(a.SubtreePrivateBytes));
        return core;
    }

    // 洩漏偵測用的快照：Private Bytes 與 Handle 數（不需要開啟程序的 handle，受保護的程序也讀得到）
    public static PccSnap Snapshot() {
        var s = new PccSnap(); s.Time = DateTime.Now;
        foreach (var p in System.Diagnostics.Process.GetProcesses()) {
            try { s.Data[p.Id] = new long[] { p.PrivateMemorySize64, p.HandleCount }; s.Names[p.Id] = p.ProcessName; } catch { }
            finally { p.Dispose(); }
        }
        return s;
    }
    // 三次取樣都增加，且總成長達門檻，才列出
    public static List<PccGrowth> Compare(PccSnap a, PccSnap b, PccSnap c, int self, long minPrivate, long minHandles) {
        var l = new List<PccGrowth>();
        foreach (var kv in a.Data) {
            int id = kv.Key; if (id == self || !b.Data.ContainsKey(id) || !c.Data.ContainsKey(id)) continue;
            if (a.Names[id] != b.Names[id] || a.Names[id] != c.Names[id]) continue;  // PID 被重新使用
            long[] x = kv.Value, y = b.Data[id], z = c.Data[id];
            bool pu = y[0] > x[0] && z[0] > y[0] && z[0] - x[0] >= minPrivate;
            bool hu = y[1] > x[1] && z[1] > y[1] && z[1] - x[1] >= minHandles;
            if (!pu && !hu) continue;
            var g = new PccGrowth(); g.Pid = id; g.Name = a.Names[id]; g.Private = z[0]; g.PrivateGrowth = z[0] - x[0]; g.Handles = z[1]; g.HandleGrowth = z[1] - x[1]; g.PrivateGrowing = pu; g.HandlesGrowing = hu;
            l.Add(g);
        }
        return l;
    }
}
'@
}
Set-PccMark 'compiled'
$pi = [PccMemInfo]::Get()
$os = Get-CimInstance Win32_OperatingSystem
if ($pi) {
    $commitUsed = $pi[0]; $commitLimit = $pi[1]; $commitPeak = $pi[2]; $ramTotal = $pi[3]; $ramAvail = $pi[4]; $sysCache = $pi[5]; $pagedPool = $pi[6]; $nonPagedPool = $pi[7]
} else {
    # 備援：Win32_OperatingSystem（沒有集區資訊）
    $commitLimit = [int64]$os.TotalVirtualMemorySize * 1KB; $commitUsed = $commitLimit - [int64]$os.FreeVirtualMemory * 1KB; $commitPeak = $null
    $ramTotal = [int64](Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory; $ramAvail = [int64]$os.FreePhysicalMemory * 1KB; $sysCache = $null; $pagedPool = $null; $nonPagedPool = $null
}
$commitPct = if ($commitLimit) { [math]::Round($commitUsed / $commitLimit * 100, 1) } else { 0 }
$ramUsedPct = if ($ramTotal) { [math]::Round((1 - $ramAvail / $ramTotal) * 100, 1) } else { 0 }

# ---- 分頁檔 ----
$autoPf = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).AutomaticManagedPagefile
$pfSettings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)
$drives = @(Get-PccDriveSnapshot)
$pageFiles = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | ForEach-Object {
    $name = "$($_.Name)"
    $set = $pfSettings | Where-Object { "$($_.Name)" -eq $name } | Select-Object -First 1
    $drv = if ($name -match '^([A-Za-z]:)') { $Matches[1].ToUpper() } else { '' }
    $dv = $drives | Where-Object Drive -eq $drv | Select-Object -First 1
    [pscustomobject]@{
        Path = $name; Drive = $drv
        AllocatedBytes = [int64]$_.AllocatedBaseSize * 1MB; CurrentUsageBytes = [int64]$_.CurrentUsage * 1MB; PeakUsageBytes = [int64]$_.PeakUsage * 1MB
        SystemManaged = ($autoPf -or -not $set -or ([int]$set.InitialSize -eq 0 -and [int]$set.MaximumSize -eq 0))
        InitialMB = $(if ($set) { [int]$set.InitialSize } else { $null }); MaximumMB = $(if ($set) { [int]$set.MaximumSize } else { $null })
        DriveFreeBytes = $(if ($dv) { [int64]$dv.FreeBytes } else { $null })
        OnSystemDrive = ($drv -eq $env:SystemDrive.ToUpper())
    }
})

# ---- 程序快照 ----
function Get-PccHideRules {
    # 要從輸出遮掉的個資樣式：每一項是 @(regex, 替換文字)，Hide-PccUser 依序套用。只做字串處理。
    # UserProfiles：使用者資料夾（完整路徑與 8.3 短檔名）；UserNames：使用者名稱；ComputerNames：電腦名稱（NetBIOS 與 DNS 主機名稱）
    param([string[]]$UserProfiles = @(), [string[]]$UserNames = @(), [string[]]$ComputerNames = @())
    $rules = New-Object System.Collections.Generic.List[object]
    # 使用者資料夾的各種寫法：C:\Users\名稱、C:/Users/名稱、/c/Users/名稱（Git Bash／MSYS）、/mnt/c/Users/名稱（WSL）、8.3 短檔名
    foreach ($f in @($UserProfiles | Where-Object { $_ } | Select-Object -Unique)) {
        if ($f -match '^([A-Za-z]):\\(.*)$') {
            $drive = $Matches[1]; $parts = @($Matches[2] -split '\\' | ForEach-Object { [regex]::Escape($_) })
            # 磁碟代號後面可接 \ 或 /；路徑分隔可重複（例如 \\ 或 //，JSON 跳脫或 shell 引號裡常見）
            $rules.Add(@(('(?i)(?:\b' + $drive + ':|/mnt/' + $drive + '|/' + $drive + ')[\\/]+' + ($parts -join '[\\/]+') + '(?![^\\/"''\s;,)\]}])'), '%USERPROFILE%'))
        }
    }
    # URL 編碼的路徑（C%3A%5CUsers%5C名稱、…%2FUsers%2F名稱）：名稱到下一個編碼的分隔符號為止
    $enc = '(?:%5C|%2F)'
    $rules.Add(@(('(?i)(' + $enc + '+Users' + $enc + '+)(?:(?!' + $enc + ')[^\\/"''\s;,&])+'), '$1<user>'))
    # 其他使用者的資料夾。名稱含空白時（C:\Users\Mary Jones\…）整段一起遮：要接著路徑分隔、引號或字串結尾才算，避免把後面的參數吃掉
    $nm = '[^\\/"''\s;,:|=+*?<>\[\]]'
    $rules.Add(@(('(?i)([\\/]Users[\\/]+)(?!Public\b|Default\b|All Users\b|%USERPROFILE%)(?:' + $nm + '+(?: ' + $nm + '+)+(?=[\\/"'']|$)|[^\\/"''\s;,]+)'), '$1<user>'))
    # WSL／Linux 的家目錄：/home/名稱、\\wsl.localhost\<發行版>\home\名稱、\\wsl$\<發行版>\home\名稱
    $rules.Add(@('(?i)([\\/]home[\\/]+)[^\\/"''\s;,:]+', '$1<user>'))
    # 使用者名稱本身（不在 Users 底下的路徑如 D:\名稱\proj、--user 名稱）。太短的名稱，以及 user、admin 這類不是個資的通用帳號名稱不遮：
    # 遮了會把 --user-data-dir 之類的旗標弄亂。前後不能緊鄰英數字，避免遮到別的字的一部分
    $generic = 'user', 'users', 'admin', 'administrator', 'owner', 'guest', 'test', 'root', 'home', 'default', 'public', 'system', 'dev', 'pc'
    foreach ($n in @($UserNames | Where-Object { $_ } | Select-Object -Unique | Sort-Object Length -Descending)) {
        $min = if ($n -match '^[\x00-\x7f]+$') { 3 } else { 2 }
        if ($n.Length -lt $min -or $generic -contains $n) { continue }
        $rules.Add(@(('(?i)(?<![A-Za-z0-9_<%])' + [regex]::Escape($n) + '(?![A-Za-z0-9_>%])'), '<user>'))
    }
    # 電腦名稱：NetBIOS 名稱最多 15 個字，DNS 主機名稱可能比較長，兩個都遮（長的先）
    foreach ($n in @($ComputerNames | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique | Sort-Object Length -Descending)) {
        $rules.Add(@(('(?i)\b' + [regex]::Escape($n) + '\b'), '<computer>'))
    }
    , $rules.ToArray()
}
$upForms = New-Object System.Collections.Generic.List[string]
if ($env:USERPROFILE) {
    $upForms.Add($env:USERPROFILE)
    try { $sp = [PccMemInfo]::ShortPath($env:USERPROFILE); if ($sp) { $upForms.Add($sp) } } catch { }
}
# DNS 主機名稱：只讀本機的設定，不做名稱查詢
$dnsHost = try { [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().HostName } catch { $null }
$script:PccHideRules = Get-PccHideRules -UserProfiles $upForms.ToArray() -UserNames @($env:USERNAME, $(if ($env:USERPROFILE) { Split-Path $env:USERPROFILE -Leaf })) -ComputerNames @($env:COMPUTERNAME, $dnsHost)
function Hide-PccUser([string]$s) {
    # 把使用者資料夾換成 %USERPROFILE%、其他使用者的資料夾與使用者名稱換成 <user>、電腦名稱換成 <computer>，避免輸出帶出個資
    if (-not $s) { return $s }
    foreach ($r in $script:PccHideRules) { $s = [regex]::Replace($s, $r[0], $r[1]) }
    $s
}
function Protect-PccCmd([string]$s) {
    # 命令列：遮蔽使用者名稱，並把 token／password／key 之類參數的值換成 ***。寧可多遮，也不要漏掉機密；只有明顯不是機密的才保留。
    # 這是樣式比對，不保證遮到所有機密（例如位置參數形式的密碼 net use \\主機\分享 密碼、引號沒有關閉的值）。
    if (-not $s) { return $s }
    $s = Hide-PccUser $s
    $full = $s   # 下面判斷命令列裡有哪些程式時用原本的文字：程式名稱可能已經被當成值遮掉（sshpass -e mysql -p密碼）
    $val = '"[^"]*"|''[^'']*''|[^\s"'']+'
    $ic = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    # Authorization 標頭：連同 Bearer／Basic 之類的類型一起遮
    $s = [regex]::Replace($s, '(?i)(\bauthorization["'']?\s*[:=]\s*)(?:[a-z]+\s+)?[^\s"'']+', '$1***')
    # 已知格式的裸 token（不論出現在哪裡）：sk-…、GitHub 的 ghp_／gho_／ghu_／ghs_／ghr_／github_pat_、Slack 的 xox?-。夠長才算，區分大小寫
    $s = [regex]::Replace($s, '(?<![A-Za-z0-9_-])(?:sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|xox[abprs]-[A-Za-z0-9-]{20,})', '***')
    # 名稱含 token／password／secret／key／auth／credential 等字的參數，後面的值換成 ***（--secret-key=x、--api-key x、MY_TOKEN=x、"token": "x"）。
    # 第一組關鍵字前面可以直接接英數字（PGPASSWORD、--authtoken、--dbpassword、SharedAccessKey、AccountKey）；
    #   pass 前面是 by、com、sur、tres、band、low、high、all 時不算（bypass、compass、ffmpeg 的 lowpass／highpass 濾波器）。
    # 第二組（auth、credential、bearer、cookie、pw、pat）太短或太常見，要是完整的一段（--pw、DB_PW、GH_PAT、--cookie）。
    # 不比對的情況（用 lookahead 排除，後面的字才能繼續被檢查）：
    #   --no-auth、--disable-auth 這類否定旗標後面接的不是它的值（--no-auth server.js）；
    #   不帶旗標符號的 auth／credential 後面接純小寫英文字的子指令（git credential fill、gh auth login）；
    #   不帶旗標符號、後面用空白接下一個字的 pass／pw／pat（一般的字，例如 first pass at it）。
    # 名稱最前面可以有底線（npm 的 _authToken=、_password=）。
    # 名稱前後用 - _ 接的段數各以 32 段為限，減少重複樣式（ab-ab-ab-…）的回溯。這不保證任何輸入都很快：例如關鍵字後面接大量連續空白，
    # 或 pass=pass=pass=… 這種一長串，時間仍隨長度平方成長。呼叫的地方都先把連續空白併成一個、截到 1000 字，所以實際上不會遇到。
    $kw = '(?<![\w-])(?!(?:--?|/)(?:no|disable|disabled|skip|without|ignore)[-_][a-z0-9_-]*(?=\s|$))(?!(?:auth|credentials?)[ \t]+(?-i:[a-z]+(?:-[a-z]+)*)(?=\s|$))(?!(?:pass|pw|pat)[ \t])' +
        '(?:--?|/)?\b_{0,2}(?<name>(?:[a-z0-9]+[-_]){0,32}(?:[a-z0-9]*?(?<kw>passphrase|password|passwd|(?<!by|com|sur|tres|band|low|high|all)pass|pwd|token|secret|api[-_]?key|access[-_]?key|private[-_]?key|account[-_]?key)|(?<kw>auth|credential|bearer|cookie|pw|pat))(?<pl>s)?(?:[-_][a-z0-9]+){0,32})\b["'']?\s*[=:\s]\s*(?=(?<val>' + $val + '))'
    # 值放在 lookahead 裡，下一次比對從「值的開頭」而不是值的後面開始：值本身又是參數名稱時（gopass --token 值、--cookie-jar --token 值、--pass token 值），
    # 分不出哪一個才是機密，兩個都遮。不能改成「看起來像旗標的就不當成值」，那樣 - 開頭的密碼（--password -abc）會留在原地。
    $sb = New-Object System.Text.StringBuilder; $done = 0
    foreach ($m in [regex]::Matches($s, $kw, $ic)) {
        $v = $m.Groups['val']; $end = $v.Index + $v.Length
        # 數量不是機密：複數的 tokens，或名稱帶 max／limit／count 等字的 token 參數，後面是純數字時保留（--tokens 5、--max-tokens=4096）
        if ($m.Groups['kw'].Value -eq 'token' -and $v.Value -match '^["'']?\d{1,9}["'']?$' -and
            ($m.Groups['pl'].Success -or $m.Groups['name'].Value -match '(?i)(^|[-_])(max|min|num|n|limit|count|budget|size|length|len|window)([-_]|$)')) { continue }
        # 編碼的第幾遍不是機密（ffmpeg -pass 1、x264 --pass 2）
        if ($m.Groups['name'].Value -eq 'pass' -and $v.Value -match '^[1-3]$') { continue }
        # Cookie: a=b; c=d 標頭：值裡有空白與分號，遮到引號或行尾
        if ($v.Value -notmatch '^["'']' -and $m.Value -match '(?i)cookie["'']?\s*:\s*$') { $q = $s.IndexOfAny([char[]]"`"'`r`n", $v.Index); $end = if ($q -ge 0) { $q } else { $s.Length } }
        # 值就是、或結尾是 -p、-a、-u、--user 這些旗標時（sshpass -p 密碼、--opt=-p 密碼、--cookie-jar -u 帳號:密碼），留著旗標，後面的值由下面各自的規則處理
        else { $end -= [regex]::Match($v.Value, '(?i)(?<![\w-])(?:-[pau]|--(?:proxy-)?user)$').Length; if ($end -eq $v.Index) { continue } }
        # 和上一段重疊時（--pass "a token b"）只把範圍延長，不重複寫 ***
        if ($v.Index -ge $done) { [void]$sb.Append($s.Substring($done, $v.Index - $done)).Append('***') }
        if ($end -gt $done) { $done = $end }
    }
    $s = $sb.Append($s.Substring($done)).ToString()
    # SAS 網址的簽章（?sv=…&sig=…）
    $s = [regex]::Replace($s, '(?i)(?<![A-Za-z0-9_])(sig=)[^&\s"'';]+', '$1***')
    # 網址裡的帳號密碼或 token（https://user:pass@host、https://ghp_xxx@github.com）
    $s = [regex]::Replace($s, '(?i)([a-z0-9+.-]://)[^/\s@]+@', '$1***@')
    # -u 帳號:密碼、--user 帳號:密碼（curl 等）：遮掉冒號後面。沒有冒號的（mysql -u root）、網址（-u https://…）、
    # 磁碟路徑（-u C:\x）、uid:gid（-u 1000:1000）保留
    $userPass = '(?:"(?<u>[^":\s]{2,}):(?!//)(?<p>[^"]*)"|''(?<u>[^'':\s]{2,}):(?!//)(?<p>[^'']*)''|(?<u>[^\s:"'']{2,}):(?!//)(?<p>[^\s"'']+))'
    $userPassMask = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($m.Groups['u'].Value -match '^\d+$' -and $m.Groups['p'].Value -match '^\d+$') { return $m.Value }
        $q = if ($m.Value.EndsWith('"')) { '"' } elseif ($m.Value.EndsWith("'")) { "'" } else { '' }
        $m.Groups['pre'].Value + $q + $m.Groups['u'].Value + ':***' + $q
    }
    $s = [regex]::Replace($s, '(?<![\w-])(?<pre>(?:(?-i:-u)|--user|--proxy-user)(?:\s+|=))' + $userPass, $userPassMask, $ic)
    # -p 值（mysql、sshpass 等的密碼）：純數字或連接埠對應（-p 8080、-p 8080:80）明顯不是密碼，其餘都遮
    $s = [regex]::Replace($s, '(?<![\w-])(-p\s+)("[^"]*"|''[^'']*''|[^\s"'']+)', [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($m.Groups[2].Value -match '^["'']?[\d.:]{1,21}["'']?$' -or $m.Groups[2].Value -eq '***') { return $m.Value }
        $m.Groups[1].Value + '***'
    })
    # 以下的寫法在別的程式是常見的一般旗標（-p8080、-pthread、-pipe、grep -P、-a），只在命令列裡出現對應的程式名稱時才套用
    $prog = { param($names) '(?i)(?:^|[\\/"''\s])(?:' + $names + ')(?:\.exe)?(?=["''\s]|$)' }
    # 連寫的 -p密碼（mysql -uroot -pXXX、7z -pXXX）、rar 的 -hp密碼：這些程式的 -p 後面一定是密碼，純數字也遮
    if ($full -match (& $prog 'mysql\w*|mariadb[\w-]*|7z[a-z]{0,2}|rar|unrar|winrar')) { $s = [regex]::Replace($s, '(?<![\w-])(-(?:hp|p))(?:' + $val + ')', '$1***') }
    # sqlcmd／osql／bcp 的 -P 密碼（大寫，可以連寫）
    if ($full -match (& $prog 'sqlcmd|osql|bcp')) { $s = [regex]::Replace($s, '(?<![\w-])(-P\s*)(?:' + $val + ')', '$1***') }
    # redis-cli -a 密碼
    if ($full -match (& $prog 'redis-cli')) { $s = [regex]::Replace($s, '(?<![\w-])(-a\s+)(?:' + $val + ')', '$1***') }
    # curl 連寫的 -u帳號:密碼，以及和其他不帶值的短旗標合寫的（-sSu 帳號:密碼）
    if ($full -match (& $prog 'curl')) { $s = [regex]::Replace($s, '(?<![\w-])(?<pre>-[0-46aBfgGiIjJklLnNOpqRsSvVZ#]{0,12}u\s*)' + $userPass, $userPassMask) }
    $s
}
function Get-PccShort([string]$s, [int]$Max = 300) { if (-not $s) { return $s }; $s = ($s -replace '\s+', ' ').Trim(); if ($s.Length -gt $Max) { $s.Substring(0, $Max) + '…' } else { $s } }

$raw = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, CommandLine, ExecutablePath, CreationDate, PrivatePageCount, WorkingSetSize, HandleCount, ThreadCount, SessionId -ErrorAction SilentlyContinue)
Set-PccMark 'processQuery'

# 不是「應用程式」的系統層程序：往上找根應用時遇到就停
$stopNames = @('system idle process', 'system', 'registry', 'secure system', 'memory compression', 'smss.exe', 'csrss.exe', 'wininit.exe', 'winlogon.exe', 'services.exe', 'lsass.exe', 'svchost.exe', 'explorer.exe', 'userinit.exe', 'sihost.exe', 'runtimebroker.exe', 'taskhostw.exe', 'dllhost.exe', 'shellexperiencehost.exe', 'startmenuexperiencehost.exe', 'applicationframehost.exe', 'wmiprvse.exe', 'fontdrvhost.exe', 'dwm.exe', 'logonui.exe', 'lockapp.exe')
# 終端機、shell 與 timeout 之類的包裝程式：當作容器，根應用優先取它們底下真正的程式（例如終端機裡的 claude、node）
$shellNames = @('cmd.exe', 'powershell.exe', 'pwsh.exe', 'bash.exe', 'sh.exe', 'zsh.exe', 'conhost.exe', 'openconsole.exe', 'windowsterminal.exe', 'wt.exe', 'mintty.exe', 'git-bash.exe', 'timeout.exe', 'env.exe', 'nohup.exe', 'xargs.exe', 'time.exe')
# 父程序結束後還留著就值得注意的程序
$orphanNames = @('bash.exe', 'sh.exe', 'zsh.exe', 'conhost.exe', 'cmd.exe', 'powershell.exe', 'pwsh.exe', 'node.exe', 'python.exe', 'pythonw.exe', 'py.exe', 'uv.exe', 'cargo.exe', 'rustc.exe', 'rust-analyzer.exe', 'git.exe', 'java.exe', 'dotnet.exe', 'deno.exe', 'bun.exe', 'ruby.exe', 'go.exe', 'gopls.exe', 'esbuild.exe', 'mintty.exe', 'timeout.exe')
$browserNames = @('brave.exe', 'chrome.exe', 'msedge.exe', 'firefox.exe', 'opera.exe', 'vivaldi.exe', 'arc.exe', 'chromium.exe')
# agent 只看程式名稱與路徑，再加上 node／python 等直譯器的命令列；瀏覽器的命令列（擴充功能名稱、網址）容易誤判，不判斷
$agentPattern = 'claude|codex|gemini|cursor|windsurf|copilot|\baider\b|opencode'
# 開發工具：開發伺服器與編輯器的命令列特徵，加上建置工具與直譯器的程式名稱（C# 端以「名稱 路徑 命令列」比對）
$devToolNames = 'cargo|rustc|rust-analyzer|python|pythonw|python3(?:\.\d+)?|py|uv|node|deno|bun|go|gopls|dotnet|msbuild|devenv|cl|cmake|ninja|make|java|javaw|ruby|php|esbuild'
$devPattern = '\bvite\b|next(\.js)? dev|webpack|npm(\.cmd)? (run|start)|pnpm|yarn|uvicorn|flask|runserver|gunicorn|nodemon|jupyter|ipykernel|\.vscode|microsoft vs code|jetbrains|(^|[\\/ "])(' + $devToolNames + ')(\.exe)?(?=[ "]|$)'
$interpNames = @('node.exe', 'bun.exe', 'deno.exe', 'python.exe', 'pythonw.exe', 'uv.exe')

$core = [PccMemCore]::Analyze([object[]]$raw, $PID, [string[]]$stopNames, [string[]]$shellNames, [string[]]$orphanNames, [string[]]$browserNames, [string[]]$interpNames, $agentPattern, $devPattern)
$procs = $core.Procs
$byPid = $core.ByPid
$sumPrivate = $core.SumPrivate
Set-PccMark 'processTree'

function Get-PccRoot($p) { $p.Root }
function Get-PccToolGuess([string]$text) {
    # 依命令列與路徑猜是哪個工具啟動的
    if (-not $text) { return $null }
    $rules = @(
        @('claude', 'Claude (Claude Code / Claude Desktop)'), @('codex', 'OpenAI Codex'), @('gemini', 'Gemini CLI'), @('cursor', 'Cursor'),
        @('windsurf|codeium', 'Windsurf'), @('copilot', 'GitHub Copilot'), @('\baider\b', 'aider'), @('opencode', 'opencode'),
        @('\.vscode|microsoft vs code|\\code\.exe', 'VS Code'), @('jetbrains|pycharm|idea64|webstorm|rider64|clion', 'JetBrains IDE'),
        @('jupyter|ipykernel', 'Jupyter'), @('\bvite\b|next(\.js)? dev|webpack|npm(\.cmd)? (run|start)|pnpm|yarn|uvicorn|flask|runserver|gunicorn|nodemon', (Msg '開發伺服器' 'Dev server')),
        @('cargo|rustc|rust-analyzer', (Msg 'Rust 建置' 'Rust build')), @('\\git\\(usr|bin|mingw64)', 'Git for Windows'), @('docker', 'Docker')
    )
    $t = $text.ToLower()
    foreach ($r in $rules) { if ($t -match $r[0]) { return $r[1] } }
    $null
}
function Get-PccAppLabel($root) {
    $n = $root.Name.ToLower(); $path = $root.Path
    if ($n -eq 'claude.exe') {
        if ($path -match 'WindowsApps\\Claude_|AnthropicClaude') { return 'Claude Desktop' }
        if ($path -match '\\claude-code\\') { return (Msg 'Claude Code（由 Claude Desktop 啟動）' 'Claude Code (launched by Claude Desktop)') }
        if ($path) { return 'Claude Code (CLI)' }
        return 'Claude'
    }
    if ($script:PccKnownApps.ContainsKey($n)) { return $script:PccKnownApps[$n] }
    $root.Name
}
$script:PccKnownApps = @{ 'brave.exe' = 'Brave'; 'chrome.exe' = 'Google Chrome'; 'msedge.exe' = 'Microsoft Edge'; 'firefox.exe' = 'Firefox'; 'opera.exe' = 'Opera'; 'vivaldi.exe' = 'Vivaldi'; 'arc.exe' = 'Arc'
    'code.exe' = 'VS Code'; 'cursor.exe' = 'Cursor'; 'windsurf.exe' = 'Windsurf'; 'vmmemwsl' = (Msg 'WSL 2 虛擬機' 'WSL 2 VM'); 'vmmem' = (Msg 'Hyper-V／WSL 虛擬機' 'Hyper-V / WSL VM'); 'windowsterminal.exe' = 'Windows Terminal'
    'node.exe' = 'Node.js'; 'python.exe' = 'Python'; 'pythonw.exe' = 'Python'; 'docker desktop.exe' = 'Docker Desktop'; 'slack.exe' = 'Slack'; 'discord.exe' = 'Discord'; 'ms-teams.exe' = 'Microsoft Teams'; 'teams.exe' = 'Microsoft Teams' }
function ConvertTo-PccAggList($list, [string]$keyName = 'Name') {
    @(foreach ($b in $list) { if ($keyName -eq 'Kind') { [pscustomobject]@{ Kind = $b.Name; Count = $b.Count; PrivateBytes = $b.PrivateBytes } } else { [pscustomobject]@{ Name = $b.Name; Count = $b.Count; PrivateBytes = $b.PrivateBytes } } })
}

# ---- 以根應用彙總（C# 已依根程序分組；這裡依顯示名稱再合併，例如多個 Claude Code session） ----
# 只有前 40 大的群組需要明細（子程序組成、命令列）；其餘只取總量，避免在記憶體吃緊時拖慢
$gi = 0
$instances = @(foreach ($g in $core.Groups) {
    $r = $g.Root; $isSys = $g.System; $detail = ($gi++ -lt 40)
    [pscustomobject]@{
        Label = $(if ($isSys) { $r.Name } else { Get-PccAppLabel $r })
        RootName = $r.Name; RootPid = $(if ($isSys) { $null } else { $r.Pid }); System = $isSys
        RootStart = $(if ($r.Start -and -not $isSys) { $r.Start.ToString('yyyy-MM-dd HH:mm') } else { $null })
        RootCommand = $(if ($isSys -or -not $detail) { $null } else { Get-PccShort (Protect-PccCmd (Get-PccShort $r.Cmd 1000)) 200 })
        Processes = $g.Processes; PrivateBytes = $g.PrivateBytes; WorkingSetBytes = $g.WorkingSetBytes; Handles = $g.Handles; Threads = $g.Threads
        Breakdown = $(if ($detail) { ConvertTo-PccAggList $g.Breakdown } else { @() })
        Kinds = $(if ($detail) { ConvertTo-PccAggList $g.Kinds 'Kind' } else { @() })
        Agent = $g.Agent; DevServer = $g.DevServer; Browser = $g.Browser
        # Session 0 是 Windows 服務（例如 vmcompute、防毒），不是使用者開的程式
        Service = (-not $isSys -and $r.Session -eq 0 -and $r.Name -notmatch '^vmmem')
        ContainsThisScan = $g.ContainsSelf
        Session = $r.Session
    }
})
function Add-PccAgg($table, [string]$key, [string]$name, [int]$count, [int64]$priv) {
    $e = $table[$key]
    if (-not $e) { $e = [pscustomobject]@{ Name = $name; Count = 0; PrivateBytes = [int64]0 }; $table[$key] = $e }
    $e.Count += $count; $e.PrivateBytes += $priv
}
$appTable = @{}
foreach ($i in $instances) {
    $a = $appTable[$i.Label]
    if (-not $a) {
        $a = [pscustomobject]@{ Label = $i.Label; RootName = $i.RootName; Instances = 0; Processes = 0; PrivateBytes = [int64]0; WorkingSetBytes = [int64]0; Handles = [int64]0; Threads = [int64]0
            Breakdown = @{}; Kinds = @{}; Agent = $false; DevServer = $false; Browser = $false; System = $i.System; Service = $false; ContainsThisScan = $false; EarliestStart = $null; Caution = '' }
        $appTable[$i.Label] = $a
    }
    $a.Instances++; $a.Processes += $i.Processes; $a.PrivateBytes += $i.PrivateBytes; $a.WorkingSetBytes += $i.WorkingSetBytes; $a.Handles += $i.Handles; $a.Threads += $i.Threads
    foreach ($b in $i.Breakdown) { Add-PccAgg $a.Breakdown $b.Name.ToLower() $b.Name $b.Count $b.PrivateBytes }
    foreach ($b in $i.Kinds) { Add-PccAgg $a.Kinds $b.Kind $b.Kind $b.Count $b.PrivateBytes }
    if ($i.Agent) { $a.Agent = $true }; if ($i.DevServer) { $a.DevServer = $true }; if ($i.Browser) { $a.Browser = $true }; if ($i.Service) { $a.Service = $true }; if ($i.ContainsThisScan) { $a.ContainsThisScan = $true }
    if ($i.RootStart -and (-not $a.EarliestStart -or $i.RootStart -lt $a.EarliestStart)) { $a.EarliestStart = $i.RootStart }
}
$inUseNote = Msg '可能有人正在使用（AI agent session、開發工具、開發伺服器或編輯器），結束前先確認是誰的、工作是否已完成或已存檔。' 'Someone may be using it (AI agent session, dev tool, dev server or editor); before ending it, confirm whose it is and that the work is finished or saved.'
$serviceNote = Msg '這是 Windows 服務或受保護的系統元件，不要直接結束；從使用它的功能調整。' 'This is a Windows service or protected system component; do not end it directly, adjust the feature that uses it instead.'
$wslNote = Msg 'WSL 裡可能有正在執行的工作，先確認再關閉。' 'Something may be running inside WSL; check before shutting it down.'
$vmNote = Msg '虛擬機（Hyper-V、Windows 沙箱、容器）裡可能有正在執行的工作，先確認再關閉。' 'Something may be running inside the VM (Hyper-V, Windows Sandbox, containers); check before shutting it down.'
# 每個應用的「注意」：findings 與 memory.json 的 apps 共用同一個判斷
function Get-PccAppCaution($a) {
    if ($a.RootName -match '^vmmemwsl$') { return $wslNote }
    if ($a.RootName -match '^vmmem') { return $vmNote }
    # Session 0 的服務就算名稱或命令列像 agent／開發工具（例如 codex-windows-sandbox-service.exe、以服務執行的 node），也要先提醒「不要直接結束」；
    # 同名的程式可能同時有使用者自己開的，所以兩條都附
    if ($a.Service -and ($a.Agent -or $a.DevServer)) { return "$serviceNote $inUseNote" }
    if ($a.Service) { return $serviceNote }
    if ($a.Agent -or $a.DevServer) { return $inUseNote }
    ''
}
$apps = @($appTable.Values | ForEach-Object {
    $_.Caution = Get-PccAppCaution $_
    $_.Breakdown = @($_.Breakdown.Values | Sort-Object PrivateBytes -Descending | Select-Object -First 6)
    $_.Kinds = @($_.Kinds.Values | ForEach-Object { [pscustomobject]@{ Kind = $_.Name; Count = $_.Count; PrivateBytes = $_.PrivateBytes } } | Sort-Object PrivateBytes -Descending | Select-Object -First 6)
    $_
} | Sort-Object PrivateBytes -Descending)
$byName = @(foreach ($b in ($core.ByName | Select-Object -First 30)) { [pscustomobject]@{ Name = $b.Name; Count = $b.Count; PrivateBytes = $b.PrivateBytes; WorkingSetBytes = $b.WorkingSetBytes; Handles = $b.Handles; Threads = $b.Threads } })
Set-PccMark 'grouped'

# ---- 孤兒程序：父程序已結束 ----
$orphans = @(foreach ($o in ($core.Orphans | Select-Object -First 200)) {
    $p = $o.Proc
    [pscustomobject]@{
        Pid = $p.Pid; Name = $p.Name; ParentPid = $p.Ppid
        Start = $(if ($p.Start) { $p.Start.ToString('yyyy-MM-dd HH:mm') } else { $null })
        AgeHours = $(if ($p.Start) { [math]::Round(((Get-Date) - $p.Start).TotalHours, 1) } else { $null })
        LikelyTool = $(Get-PccToolGuess $o.Text)
        Command = Get-PccShort (Protect-PccCmd (Get-PccShort $p.Cmd 1000)) 200
        PrivateBytes = $p.Private; SubtreeProcesses = $o.SubtreeProcesses; SubtreePrivateBytes = $o.SubtreePrivateBytes
        Session = $p.Session
    }
})
$orphanTotal = $core.Orphans.Count
Set-PccMark 'orphans'

# ---- 洩漏偵測：取樣期間 Private Bytes 或 Handle 數持續成長 ----
$samples = New-Object System.Collections.Generic.List[object]
if ($SampleSeconds -gt 0) {
    $interval = [math]::Max(1, [int]($SampleSeconds * 1000 / 2))
    for ($i = 0; $i -lt 3; $i++) {
        if ($i) { Start-Sleep -Milliseconds $interval }
        $samples.Add([PccMemCore]::Snapshot())
    }
}
$growing = @()
if ($samples.Count -ge 3) {
    $minutes = [math]::Max(0.01, ($samples[2].Time - $samples[0].Time).TotalMinutes)
    $growing = @(foreach ($g in [PccMemCore]::Compare($samples[0], $samples[1], $samples[2], $PID, 32MB, 300)) {
        $p = $null; [void]$byPid.TryGetValue($g.Pid, [ref]$p)
        [pscustomobject]@{
            Pid = $g.Pid; Name = "$($g.Name).exe"
            App = $(if ($p -and $p.Root) { Get-PccAppLabel $p.Root } else { $null })
            PrivateBytes = $g.Private; PrivateGrowthBytes = $g.PrivateGrowth; PrivateMBPerMin = [math]::Round($g.PrivateGrowth / 1MB / $minutes, 1); PrivateGrowing = $g.PrivateGrowing
            Handles = $g.Handles; HandleGrowth = $g.HandleGrowth; HandlesPerMin = [math]::Round($g.HandleGrowth / $minutes, 0); HandlesGrowing = $g.HandlesGrowing
            Command = $(if ($p) { Get-PccShort (Protect-PccCmd (Get-PccShort $p.Cmd 1000)) 160 } else { $null })
            # Session 0 是 Windows 服務（例如 MsMpEng 防毒），不能也不該由使用者重新啟動
            Service = [bool]($p -and $p.Session -eq 0)
            InUse = [bool]($p -and $p.Root -and ($p.Root.Name + ' ' + $p.Root.Path + ' ' + $p.Cmd) -match ($agentPattern + '|' + $devPattern))
        }
    })
    $growing = @($growing | Sort-Object PrivateMBPerMin -Descending)
}

Set-PccMark 'sampled'
# ---- WSL／Hyper-V ----
$vm = @($core.Find('^vmmem') | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Pid = $_.Pid; WorkingSetBytes = $_.WS; PrivateBytes = $_.Private; Bytes = [math]::Max($_.WS, $_.Private) } })
$wslVm = @($vm | Where-Object Name -eq 'vmmemWSL')
$wslBytes = [int64](($wslVm | Measure-Object Bytes -Sum).Sum)
$wslCfgPath = Join-Path $env:USERPROFILE '.wslconfig'
$wslCfg = [ordered]@{ exists = $false; memory = $null; swap = $null; autoMemoryReclaim = $null; error = $null }
if (Test-Path -LiteralPath $wslCfgPath -PathType Leaf) {
    $wslCfg.exists = $true
    try {
        $section = ''
        foreach ($line in [System.IO.File]::ReadAllLines($wslCfgPath)) {
            $l = ($line -replace '[#;].*$', '').Trim()
            if ($l -match '^\[(.+)\]$') { $section = $Matches[1].Trim().ToLower(); continue }
            if ($l -match '^([^=]+?)\s*=\s*(.*)$') {
                $k = $Matches[1].Trim().ToLower(); $v = $Matches[2].Trim()
                if ($section -eq 'wsl2' -and $k -eq 'memory') { $wslCfg.memory = $v }
                elseif ($section -eq 'wsl2' -and $k -eq 'swap') { $wslCfg.swap = $v }
                elseif ($section -eq 'experimental' -and $k -eq 'automemoryreclaim') { $wslCfg.autoMemoryReclaim = $v }
            }
        }
    } catch { $wslCfg.error = Hide-PccUser $_.Exception.Message }
}

# ---- 收效能計數器結果 ----
$lists = [ordered]@{ status = 'ok'; standbyBytes = $null; modifiedBytes = $null; freeZeroBytes = $null; note = $null }
$waitMs = [math]::Max(0, ($CounterTimeoutSeconds * 1000) - [int]((Get-Date) - $started).TotalMilliseconds)
try {
    if ($counterAsync.AsyncWaitHandle.WaitOne($waitMs)) {
        $cr = @($counterPs.EndInvoke($counterAsync))
        if ($cr.Count) {
            $lists.standbyBytes = [int64]$cr[0].StandbyCacheNormalPriorityBytes + [int64]$cr[0].StandbyCacheReserveBytes + [int64]$cr[0].StandbyCacheCoreBytes
            $lists.modifiedBytes = [int64]$cr[0].ModifiedPageListBytes; $lists.freeZeroBytes = [int64]$cr[0].FreeAndZeroPageListBytes
        } else { $lists.status = 'unavailable'; $lists.note = (Msg '效能資料類別沒有回傳資料' 'The performance data class returned nothing') }
    } else {
        $lists.status = 'timeout'; $lists.note = (Msg "效能資料在 $CounterTimeoutSeconds 秒內沒有回應（WMI 效能提供者第一次啟動可能很慢），Standby／Modified 無法取得" "Performance data did not respond within $CounterTimeoutSeconds s (the WMI performance provider can be slow the first time); Standby/Modified unavailable")
        [void]$counterPs.BeginStop($null, $null)
    }
} catch { $lists.status = 'unavailable'; $lists.note = $_.Exception.Message }
Set-PccMark 'counters'
$compression = $core.Find('^Memory Compression$') | Select-Object -First 1
$compressedWs = if ($compression) { $compression.WS } else { $null }

# ---- 結論 ----
$findings = New-Object System.Collections.Generic.List[object]
function Add-MemFinding {
    param([string]$Severity, [string]$Kind, [string]$Title, [string]$Who, [int64]$Bytes = 0, [string]$Why, [string]$Advice, [string]$UserAction, [string]$Caution = '', [int64]$EstimatedFreeBytes = 0)
    $findings.Add([pscustomobject]@{ Severity = $Severity; Area = $areaMem; Kind = $Kind; Title = $Title; Who = $Who; Bytes = $Bytes; Why = $Why; Advice = $Advice; UserAction = $UserAction; Caution = $Caution; EstimatedFreeBytes = $EstimatedFreeBytes })
}
$S = { param($b) Format-PccSize $b }
$noKill = Msg '由你決定要關閉哪些；這個工具不會自動結束任何程序。' 'You decide what to close; this tool never ends processes on its own.'
function Get-PccAppAdvice($a) {
    $est = & $S $a.PrivateBytes
    $serviceAdvice = Msg "$($a.Label) 是 Windows 服務（Session 0），不要直接結束它；先找出是哪個功能在用它（例如 vmcompute 對應 WSL、Docker、Windows 沙箱；MsMpEng 是防毒），從那個功能關閉或調整，用量就會下降。" "$($a.Label) is a Windows service (session 0); do not end it directly. Find the feature that uses it (vmcompute serves WSL, Docker and Windows Sandbox; MsMpEng is antivirus) and close or adjust that feature instead."
    if ($a.Browser) {
        $tabs = $a.Kinds | Where-Object Kind -in 'renderer', 'tab' | Select-Object -First 1
        $ext = $a.Kinds | Where-Object Kind -eq 'extension' | Select-Object -First 1
        $t = if ($tabs) { Msg "分頁程序 $($tabs.Count) 個共 $(& $S $tabs.PrivateBytes)" "$($tabs.Count) tab processes using $(& $S $tabs.PrivateBytes)" } else { '' }
        $e = if ($ext) { Msg "，擴充功能 $($ext.Count) 個共 $(& $S $ext.PrivateBytes)" ", $($ext.Count) extensions using $(& $S $ext.PrivateBytes)" } else { '' }
        return (Msg "關閉不用的 $($a.Label) 分頁（$t$e），或開啟「記憶體節省」讓閒置分頁休眠；完全關閉約可釋放 $est（估計值）。" "Close $($a.Label) tabs you are not using ($t$e), or turn on Memory Saver so idle tabs sleep; closing it completely frees about $est (estimate).")
    }
    # Windows 服務（Session 0）先判斷：就算它看起來像 agent 或開發工具，也不能建議使用者直接結束
    if ($a.Service -and $a.RootName -notmatch '^vmmem') { return $serviceAdvice }
    if ($a.Agent) { return (Msg "結束已完成的 $($a.Label) session，或存檔後重新啟動它（會一併收掉底下的 node、bash、編譯器等子程序）；全部結束約可釋放 $est（估計值）。" "End $($a.Label) sessions that are finished, or restart it after saving (this also ends its node, bash and compiler child processes); ending all of it frees about $est (estimate).") }
    if ($a.RootName -match '^vmmemwsl$') { return (Msg "見 WSL 的建議；關閉 WSL 約可釋放 $est（估計值）。" "See the WSL advice; shutting WSL down frees about $est (estimate).") }
    if ($a.RootName -match '^vmmem') { return (Msg "這是虛擬機（Hyper-V、Windows 沙箱、Docker 等）的記憶體；從對應的管理工具關閉不用的虛擬機或容器，約可釋放 $est（估計值）。" "This is VM memory (Hyper-V, Windows Sandbox, Docker and so on); shut down VMs or containers you do not use from their own tool to free about $est (estimate).") }
    if ($a.DevServer) { return (Msg "確認建置、測試、開發伺服器或編輯器是否還在用，停止不再需要的；全部結束約可釋放 $est（估計值）。" "Check whether the builds, tests, dev servers or editors are still needed and stop the ones that are not; ending all of them frees about $est (estimate).") }
    Msg "不用時關閉 $($a.Label)；關閉約可釋放 $est（估計值）。" "Close $($a.Label) when not in use; closing it frees about $est (estimate)."
}
$userApps = @($apps | Where-Object { -not $_.System })
$top3 = @($userApps | Select-Object -First 3)
$top3Text = ($top3 | ForEach-Object { Msg "$($_.Label) $(& $S $_.PrivateBytes)（$($_.Processes) 個程序）" "$($_.Label) $(& $S $_.PrivateBytes) ($($_.Processes) processes)" }) -join $sep
$commitTxt = "$(& $S $commitUsed) / $(& $S $commitLimit)"
$top3Caution = (@($top3 | ForEach-Object { $_.Caution } | Where-Object { $_ } | Select-Object -Unique)) -join ' '
# 預估可釋放量不含 Windows 服務（不該由使用者結束）
$top3Free = [int64](($top3 | Where-Object { -not $_.Service } | Measure-Object PrivateBytes -Sum).Sum)
if ($commitPct -ge 80) {
    $sev = if ($commitPct -ge 90) { 'critical' } else { 'warn' }
    Add-MemFinding $sev 'commit' (Msg "已認可記憶體 $commitPct%（$commitTxt）：前三大來源是 $top3Text" "Committed memory at $commitPct% ($commitTxt): top three sources are $top3Text") `
        $top3Text $commitUsed `
        (Msg "已認可（commit）是所有程式向系統「預訂」的記憶體總和，上限＝實體記憶體＋分頁檔。到頂時新的配置會失敗：程式當掉、出現記憶體不足、系統變得很卡。這和「可用實體記憶體少」不同，後者常常只是快取。" "Commit is the total memory all programs have reserved from the system; the limit is physical RAM plus the page file. When it is full, new allocations fail: programs crash, out-of-memory errors appear and the system crawls. This is different from low available physical memory, which is often just cache.") `
        (($top3 | ForEach-Object { Get-PccAppAdvice $_ }) -join ' ') $noKill $top3Caution $top3Free
} elseif ($ramTotal -and ($ramAvail / $ramTotal) -lt 0.08) {
    Add-MemFinding 'info' 'available' (Msg "可用實體記憶體只剩 $(& $S $ramAvail)，但已認可只有 $commitPct%" "Only $(& $S $ramAvail) physical memory available, but commit is only $commitPct%") `
        (Msg '整體' 'Overall') $ramAvail (Msg 'Windows 會把空閒記憶體拿來當快取（Standby），需要時立刻釋放；已認可沒有接近上限時，這通常不是問題。' 'Windows uses free memory as cache (Standby) and releases it instantly when needed; while commit is not near its limit, this is usually not a problem.') `
        (Msg '若覺得卡，先看下面記憶體用量最大的應用程式。' 'If the PC feels slow, look at the largest applications below first.') (Msg '通常不需要處理。' 'Usually nothing to do.')
}

# 個別應用程式（WSL 另外處理）
$bigApps = @($userApps | Where-Object { $_.RootName -notmatch '^vmmemwsl$' -and $_.PrivateBytes -ge [math]::Max(2GB, $ramTotal * 0.08) } | Select-Object -First 5)
foreach ($a in $bigApps) {
    $sev = if ($commitPct -ge 80) { 'warn' } else { 'info' }
    $bd = ($a.Breakdown | Select-Object -First 4 | ForEach-Object { "$($_.Name) x$($_.Count) $(& $S $_.PrivateBytes)" }) -join $sep
    $why = if ($a.Browser) { Msg '瀏覽器的每個分頁、擴充功能都是獨立程序，這是設計上的隔離；分頁和擴充功能越多，佔用越多。' 'Each browser tab and extension is a separate process by design; more tabs and extensions use more memory.' }
        elseif ($a.Service) { Msg 'Windows 服務在背景執行，用量通常來自使用它的功能（虛擬機、容器、防毒掃描等）。' 'A Windows service runs in the background; its usage usually comes from the feature that uses it (VMs, containers, antivirus scans).' }
        elseif ($a.Agent) { Msg 'AI agent 每個 session 會啟動 node、bash、編譯器等子程序；長時間執行或 session 結束後沒有收掉的子程序會累積。' 'Each AI agent session starts node, bash, compilers and other child processes; they pile up over long sessions or when they are not cleaned up after a session ends.' }
        else { Msg '這個應用程式的 Private Bytes（無法和其他程式共用、計入已認可的記憶體）偏高。' 'This application has high Private Bytes (memory that cannot be shared and counts toward commit).' }
    $selfNote = if ($a.ContainsThisScan) { Msg '（這一組也包含正在執行這次掃描的程序）' ' (this group also contains the process running this scan)' } else { '' }
    Add-MemFinding $sev 'app' (Msg "$($a.Label)：$($a.Processes) 個程序，Private $(& $S $a.PrivateBytes)$selfNote" "$($a.Label): $($a.Processes) processes, $(& $S $a.PrivateBytes) private$selfNote") `
        (Msg "$($a.Label)（$($a.Instances) 個獨立的根程序；最早 $($a.EarliestStart) 啟動）：$bd" "$($a.Label) ($($a.Instances) separate root processes; earliest started $($a.EarliestStart)): $bd") $a.PrivateBytes $why (Get-PccAppAdvice $a) $noKill `
        $a.Caution $(if ($a.Service) { 0 } else { $a.PrivateBytes })
}

# WSL
if ($wslBytes -ge [math]::Max(2GB, $ramTotal * 0.1)) {
    $limitTxt = if ($wslCfg.memory) { Msg "目前 .wslconfig 設定 memory=$($wslCfg.memory)" "the current .wslconfig sets memory=$($wslCfg.memory)" } else { Msg "沒有設定 memory=，預設上限是實體記憶體的 50%（約 $(& $S ($ramTotal / 2))）" "memory= is not set, so the default limit is 50% of physical memory (about $(& $S ($ramTotal / 2)))" }
    $adv = if ($wslCfg.memory) { Msg '若 WSL 裡沒有在跑需要大量記憶體的工作，可以把 memory= 調小。' 'If nothing in WSL needs much memory, lower memory=.' } else { Msg '可以在開始功能表的「WSL Settings」或 %USERPROFILE%\.wslconfig 的 [wsl2] 加上 memory=8GB（依需要調整）限制上限；改完要等 WSL 完全停止（或執行 wsl --shutdown）後重新啟動才生效。' 'Limit it with WSL Settings from the Start menu, or add memory=8GB (adjust as needed) under [wsl2] in %USERPROFILE%\.wslconfig; the change applies after WSL fully stops (or wsl --shutdown) and starts again.' }
    Add-MemFinding $(if ($commitPct -ge 80) { 'warn' } else { 'info' }) 'wsl' (Msg "WSL 2 虛擬機佔用 $(& $S $wslBytes)" "The WSL 2 VM is using $(& $S $wslBytes)") `
        'vmmemWSL' $wslBytes (Msg "vmmemWSL 是 WSL 2（以及用 WSL 的 Docker Desktop）的虛擬機；Linux 裡的程式和檔案快取都算在這裡。$limitTxt。" "vmmemWSL is the WSL 2 VM (also used by Docker Desktop); Linux programs and the Linux file cache count here. $(($limitTxt.Substring(0,1).ToUpper() + $limitTxt.Substring(1))).") `
        ($adv + (Msg ' 要立刻釋放可以執行 wsl --shutdown：它會立即關閉所有 WSL 發行版與虛擬機，裡面正在跑的程式（Docker 容器、開發伺服器、未存檔的編輯器）都會結束。' ' To free it now, run wsl --shutdown: it immediately stops every WSL distribution and the VM, ending everything running inside (Docker containers, dev servers, unsaved editors).')) `
        (Msg '由你決定是否關閉 WSL 或修改 .wslconfig；這個工具只讀取設定，不會修改。' 'You decide whether to shut down WSL or edit .wslconfig; this tool only reads the settings and never changes them.') `
        $wslNote $wslBytes
}

# 孤兒程序
if ($orphans.Count) {
    $oPriv = [int64](($orphans | Measure-Object SubtreePrivateBytes -Sum).Sum)
    $byTool = ($orphans | Group-Object { if ($_.LikelyTool) { $_.LikelyTool } else { Msg '不明' 'unknown' } } | Sort-Object Count -Descending | Select-Object -First 4 | ForEach-Object { "$($_.Name) $($_.Count)" }) -join $sep
    $byNm = ($orphans | Group-Object Name | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join $sep
    $oldest = ($orphans | Where-Object Start | Sort-Object Start | Select-Object -First 1).Start
    $sev = if ($orphanTotal -ge 10 -or $oPriv -ge 1GB) { 'warn' } else { 'info' }
    Add-MemFinding $sev 'orphans' (Msg "$orphanTotal 個父程序已結束的殘留程序（共 $(& $S $oPriv)）" "$orphanTotal leftover processes whose parent has exited ($(& $S $oPriv) total)") `
        (Msg "$byNm；可能來源：$byTool；最早 $oldest 啟動" "$byNm; likely sources: $byTool; oldest started $oldest") $oPriv `
        (Msg '啟動它們的程式（終端機、AI agent session、編輯器）已經結束，這些子程序卻還留著；常見於關掉 agent 或終端機後沒被收掉的 bash、conhost、node、python。也有些是刻意在背景執行的服務。' 'The program that started them (terminal, AI agent session, editor) has exited but these children are still running; typical for bash, conhost, node and python left behind after closing an agent or terminal. Some are background services started on purpose.') `
        (Msg '對照 memory.json 的 orphans（命令列、啟動時間、可能來源），確認是已經不用的工作留下的，再自行在工作管理員結束，或重新開機一次清掉。' 'Check orphans in memory.json (command line, start time, likely source) to confirm they belong to work you are done with, then end them yourself in Task Manager or restart once to clear them.') `
        $noKill (Msg '有些可能是仍在執行的背景工作或別的 agent 正在用的程序，看啟動時間和命令列確認是誰的。' 'Some may be background jobs still in use or processes another agent is using; check the start time and command line to see whose they are.') $oPriv
}

# 大量 shell 程序
$shellCount = @($core.Find('^(cmd|powershell|pwsh|bash|sh|zsh|conhost|openconsole|mintty)\.exe$'))
if ($shellCount.Count -ge 50) {
    $owners = ($shellCount | Group-Object { $r = Get-PccRoot $_; Get-PccAppLabel $r } | Sort-Object Count -Descending | Select-Object -First 4 | ForEach-Object { "$($_.Name) $($_.Count)" }) -join $sep
    $names = ($shellCount | Group-Object Name | Sort-Object Count -Descending | Select-Object -First 4 | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join $sep
    $shPriv = [int64](($shellCount | Measure-Object Private -Sum).Sum)
    Add-MemFinding $(if ($shellCount.Count -ge 100 -or $shPriv -ge 2GB) { 'warn' } else { 'info' }) 'shells' (Msg "有 $($shellCount.Count) 個終端機／shell 程序（$names）" "$($shellCount.Count) terminal/shell processes ($names)") `
        (Msg "主要屬於：$owners" "Mostly owned by: $owners") $shPriv `
        (Msg '每個 shell 單獨不大，但大量累積會佔用記憶體、Handle 與執行緒，通常代表 agent session 或終端機分頁開太多、或結束後沒有收掉。' 'Each shell is small, but hundreds add up in memory, handles and threads; usually too many agent sessions or terminal tabs, or ones that were not cleaned up.') `
        (Msg '關閉不用的終端機分頁與 agent session；殘留的見孤兒程序。' 'Close terminal tabs and agent sessions you no longer use; see leftover processes for orphans.') $noKill $inUseNote $shPriv
}

# 洩漏
if ($growing.Count) {
    $g5 = @($growing | Select-Object -First 5)
    $list = ($g5 | ForEach-Object {
        $parts = @()
        if ($_.PrivateGrowing) { $parts += (Msg "Private +$($_.PrivateMBPerMin) MB/分" "private +$($_.PrivateMBPerMin) MB/min") }
        if ($_.HandlesGrowing) { $parts += (Msg "Handle +$($_.HandlesPerMin)/分" "handles +$($_.HandlesPerMin)/min") }
        "$($_.Name) (PID $($_.Pid)$(if ($_.App) { ', ' + $_.App })) $($parts -join ', ')"
    }) -join $sep
    $fast = @($growing | Where-Object { $_.PrivateMBPerMin -ge 200 -or $_.HandlesPerMin -ge 2000 })
    $leakApps = @($growing | Where-Object { -not $_.Service })
    $leakSvc = @($growing | Where-Object { $_.Service })
    $leakAdvice = @()
    if ($leakApps.Count) { $leakAdvice += (Msg '過幾分鐘再跑一次 scan-memory（可加大 -SampleSeconds）；若持續成長且沒有在做事，存檔後重新啟動該程式並回報給開發者。' 'Run scan-memory again in a few minutes (a larger -SampleSeconds helps); if it keeps growing while idle, save your work, restart the program and report it to its developer.') }
    if ($leakSvc.Count) { $leakAdvice += (Msg "$(($leakSvc | ForEach-Object Name | Select-Object -Unique) -join $sep) 是 Windows 服務（例如防毒正在掃描），不要自行結束或重新啟動；過一段時間再看，若一直成長，更新 Windows／該軟體或回報廠商。" "$(($leakSvc | ForEach-Object Name | Select-Object -Unique) -join $sep) is a Windows service (for example antivirus scanning); do not end or restart it yourself. Check again later; if it keeps growing, update Windows or that software, or report it to the vendor.") }
    $leakCaution = @()
    if ($growing | Where-Object { $_.InUse -or $_.App -match $agentPattern }) { $leakCaution += $inUseNote }
    if ($leakSvc.Count) { $leakCaution += $serviceNote }
    Add-MemFinding $(if ($fast.Count) { 'warn' } else { 'info' }) 'leak' (Msg "$($growing.Count) 個程序在 $SampleSeconds 秒內持續成長" "$($growing.Count) processes kept growing over $SampleSeconds s") `
        $list ([int64](($g5 | Measure-Object PrivateGrowthBytes -Sum).Sum)) `
        (Msg '三次取樣都在增加。可能是記憶體或 Handle 洩漏，也可能只是正在載入、編譯或處理大量資料；短時間取樣無法斷定。' 'All three samples increased. It may be a memory or handle leak, or just loading, compiling or processing data; a short sample cannot tell them apart.') `
        ($leakAdvice -join ' ') $noKill ($leakCaution -join ' ')
}

# 核心集區（過大常是驅動程式洩漏）
if ($null -ne $nonPagedPool) {
    $npWarn = [math]::Max(3GB, $ramTotal * 0.1); $npInfo = [math]::Max(1GB, $ramTotal * 0.04)
    $pWarn = [math]::Max(6GB, $ramTotal * 0.2); $pInfo = [math]::Max(3GB, $ramTotal * 0.1)
    $poolAdvice = Msg '先重新開機，觀察集區是否又持續變大；若會，用 RAMMap 或 WDK 的 poolmon（需要系統管理員）找出佔用最多的集區標籤對應的驅動程式，再更新該驅動程式（常見是網路、VPN、防毒、虛擬化、顯示卡驅動）。' 'Restart first and watch whether the pool grows again; if it does, use RAMMap or poolmon from the WDK (needs admin) to find the pool tag and driver using the most, then update that driver (often network, VPN, antivirus, virtualization or graphics drivers).'
    $poolWhy = Msg '核心集區是驅動程式與系統核心使用的記憶體，不屬於任何程序；持續變大常是驅動程式洩漏。數值會隨 VM、網路流量、檔案快取中繼資料而變，單次偏高不代表一定有問題。' 'Kernel pools are memory used by drivers and the kernel, outside any process; steady growth is often a driver leak. They vary with VMs, network traffic and file metadata, so one high reading is not proof of a problem.'
    if ($nonPagedPool -ge $npInfo) { Add-MemFinding $(if ($nonPagedPool -ge $npWarn) { 'warn' } else { 'info' }) 'pool' (Msg "非分頁集區 $(& $S $nonPagedPool)" "Non-paged pool at $(& $S $nonPagedPool)") (Msg '核心／驅動程式' 'Kernel / drivers') $nonPagedPool $poolWhy $poolAdvice (Msg '需要的話由你或系統管理員檢查驅動程式。' 'If needed, you or an administrator check the drivers.') }
    if ($pagedPool -ge $pInfo) { Add-MemFinding $(if ($pagedPool -ge $pWarn) { 'warn' } else { 'info' }) 'pool' (Msg "分頁集區 $(& $S $pagedPool)" "Paged pool at $(& $S $pagedPool)") (Msg '核心／驅動程式' 'Kernel / drivers') $pagedPool $poolWhy $poolAdvice (Msg '需要的話由你或系統管理員檢查驅動程式。' 'If needed, you or an administrator check the drivers.') }
}

# 分頁檔
$pfTotal = [int64](($pageFiles | Measure-Object AllocatedBytes -Sum).Sum)
if (-not $pageFiles.Count) {
    Add-MemFinding $(if ($commitPct -ge 80) { 'warn' } else { 'info' }) 'pagefile' (Msg '沒有分頁檔' 'No page file') (Msg '系統設定' 'System setting') 0 `
        (Msg '沒有分頁檔時已認可上限就等於實體記憶體，很容易到頂，部分程式也假設分頁檔存在。' 'Without a page file the commit limit equals physical RAM, so it fills up easily, and some programs assume a page file exists.') `
        (Msg '在「系統 > 關於 > 進階系統設定 > 效能 > 進階 > 虛擬記憶體」改回「自動管理」。' 'In System > About > Advanced system settings > Performance > Advanced > Virtual memory, switch back to automatic management.') (Msg '需要你自己修改並重新開機；這個工具不會改設定。' 'You change it yourself and restart; this tool never changes settings.')
} else {
    foreach ($pf in $pageFiles) {
        if ($commitPct -ge 80 -and $pf.SystemManaged -and $null -ne $pf.DriveFreeBytes -and $pf.DriveFreeBytes -lt 10GB) {
            Add-MemFinding 'warn' 'pagefile' (Msg "分頁檔所在的 $($pf.Drive) 只剩 $(& $S $pf.DriveFreeBytes)" "$($pf.Drive), which holds the page file, has only $(& $S $pf.DriveFreeBytes) free") $pf.Path $pf.DriveFreeBytes `
                (Msg '系統管理的分頁檔會在已認可快滿時自動變大，但所在磁碟沒有空間就長不大，已認可上限也就卡住。' 'A system-managed page file grows automatically when commit is nearly full, but it cannot grow without free space on its drive, so the commit limit stays stuck.') `
                (Msg "清出 $($pf.Drive) 的空間（見清理建議），或在虛擬記憶體設定把分頁檔放到空間較多的磁碟。" "Free up space on $($pf.Drive) (see the cleanup suggestions), or move the page file to a drive with more space in the virtual memory settings.") (Msg '需要你自己處理；這個工具不會改設定。' 'You handle it yourself; this tool never changes settings.')
        }
        if (-not $pf.OnSystemDrive) {
            Add-MemFinding 'info' 'pagefile' (Msg "分頁檔在 $($pf.Drive)（不在系統磁碟）" "The page file is on $($pf.Drive) (not the system drive)") $pf.Path $pf.AllocatedBytes `
                (Msg "已認可上限＝實體記憶體＋所有分頁檔大小（目前分頁檔共 $(& $S $pfTotal)），跟分頁檔在哪顆磁碟無關；放在別的磁碟本身不是問題。要注意的是那顆磁碟的空間與速度：滿了分頁檔就無法擴大，傳統硬碟或外接碟會讓換頁很慢，外接碟拔掉時分頁檔也會消失。" "The commit limit = physical RAM + all page files ($(& $S $pfTotal) right now), regardless of which drive holds them; another drive is not a problem in itself. What matters is that drive's space and speed: when it is full the page file cannot grow, a hard disk or external drive makes paging slow, and an external drive takes the page file with it when unplugged.") `
                (Msg '通常不需要處理；確認那顆磁碟是內接 SSD 且有足夠空間即可。' 'Usually nothing to do; just make sure that drive is an internal SSD with enough free space.') (Msg '不需要。' 'Nothing.')
        }
    }
}

# 未歸屬到程序的已認可量
$unattributed = $commitUsed - $sumPrivate
if ($unattributed -ge [math]::Max(8GB, $commitUsed * 0.25)) {
    Add-MemFinding 'info' 'unattributed' (Msg "約 $(& $S $unattributed) 的已認可記憶體不屬於任何程序的 Private Bytes" "About $(& $S $unattributed) of commit is not in any process's Private Bytes") (Msg '核心、驅動程式、共用記憶體' 'Kernel, drivers, shared memory') $unattributed `
        (Msg "已認可 $(& $S $commitUsed) 減去所有程序 Private Bytes 合計 $(& $S $sumPrivate)。差額通常是核心集區（分頁 $(& $S $pagedPool)、非分頁 $(& $S $nonPagedPool)）、以分頁檔為後盾的共用記憶體區段（例如瀏覽器、GPU 驅動、虛擬機用的共用記憶體）與驅動程式配置；也有部分受保護程序讀不到 Private Bytes。" "Commit $(& $S $commitUsed) minus the sum of all process Private Bytes $(& $S $sumPrivate). The rest is usually kernel pools (paged $(& $S $pagedPool), non-paged $(& $S $nonPagedPool)), page-file-backed shared sections (used by browsers, GPU drivers, VMs) and driver allocations; some protected processes also hide their Private Bytes.") `
        (Msg '關閉大型應用程式通常也會釋放它們建立的共用記憶體；若重新開機後很快又變大，再檢查驅動程式。' 'Closing large applications usually also frees the shared memory they created; if it grows back quickly after a restart, check drivers.') (Msg '通常不需要處理。' 'Usually nothing to do.')
}

$order = @{ critical = 0; warn = 1; info = 2 }
$sorted = @($findings | Sort-Object @{ Expression = { $order[$_.Severity] } }, @{ Expression = { $_.Bytes }; Descending = $true })
$elapsed = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)

$result = [ordered]@{
    collectedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
    lang = $script:PccLang
    seconds = $elapsed
    timings = $timings
    sampleSeconds = $SampleSeconds
    system = [ordered]@{
        ramTotalBytes = $ramTotal; ramAvailableBytes = $ramAvail; ramUsedPercent = $ramUsedPct
        commitUsedBytes = $commitUsed; commitLimitBytes = $commitLimit; commitPeakBytes = $commitPeak; commitPercent = $commitPct
        systemCacheBytes = $sysCache; pagedPoolBytes = $pagedPool; nonPagedPoolBytes = $nonPagedPool
        compressedWorkingSetBytes = $compressedWs
        standbyBytes = $lists.standbyBytes; modifiedBytes = $lists.modifiedBytes; freeZeroBytes = $lists.freeZeroBytes; listsStatus = $lists.status; listsNote = $lists.note
        processCount = $procs.Count; sumPrivateBytes = $sumPrivate; unattributedCommitBytes = $unattributed
    }
    pageFiles = $pageFiles
    pageFileAutoManaged = $autoPf
    apps = @($apps | Select-Object -First ([math]::Max($Top, 20)))
    appInstances = @($instances | Where-Object { -not $_.System } | Sort-Object PrivateBytes -Descending | Select-Object -First 25)
    byName = @($byName | Select-Object -First 30)
    orphanCount = $orphanTotal
    orphans = $orphans
    growing = $growing
    wsl = [ordered]@{ vmProcesses = $vm; wslVmBytes = $wslBytes; wslconfig = $wslCfg; defaultLimitNote = (Msg '沒有設定 memory= 時，WSL 2 預設最多使用實體記憶體的 50%（Microsoft Learn：WSL 進階設定）。' 'Without memory=, WSL 2 uses up to 50% of physical memory by default (Microsoft Learn: Advanced settings configuration in WSL).') }
    findings = $sorted
}
Save-PccJson $result (Join-Path $SessionDir 'memory.json')

# ---- 文字輸出：結論放前面，控制在約 5000 字內（桌面版只送前 6000 字給模型） ----
$label = @{ critical = (Msg '嚴重' 'CRITICAL'); warn = (Msg '注意' 'WARN'); info = (Msg '資訊' 'INFO') }
# 以「區塊」為單位截斷：一個 finding 要嘛完整出現（含「注意」），要嘛只留標題與「注意」，不會切掉一半
$blocks = New-Object System.Collections.Generic.List[object]
$cC = @($sorted | Where-Object Severity -eq 'critical').Count; $wC = @($sorted | Where-Object Severity -eq 'warn').Count; $iC = @($sorted | Where-Object Severity -eq 'info').Count
$header = Msg "記憶體分析完成（$elapsed 秒，唯讀，沒有結束任何程序）：嚴重 $cC、注意 $wC、資訊 $iC" "Memory analysis done ($elapsed s, read-only, nothing was ended): $cC critical, $wC warnings, $iC info"
$hasCommit = [bool]($sorted | Where-Object Kind -eq 'commit')
$top3Labels = @($top3 | ForEach-Object Label)
$seenCaution = @{}
foreach ($f in $sorted) {
    $title = "[{0}] {1}" -f $label[$f.Severity], (Get-PccShort $f.Title 260)
    $cautionLine = $null
    if ($f.Caution) {
        if ($seenCaution.ContainsKey($f.Caution)) { $cautionLine = Msg '  注意：同上，先確認是誰的、是否有人在用。' '  Caution: as above; confirm whose it is and whether it is in use.' }
        else { $seenCaution[$f.Caution] = 1; $cautionLine = (Msg '  注意：' '  Caution: ') + (Get-PccShort $f.Caution 400) }
    }
    $full = New-Object System.Collections.Generic.List[string]; $full.Add($title)
    # 已在 commit 結論中給過建議的前三大應用，只補一行組成，節省篇幅
    if ($f.Kind -eq 'app' -and $hasCommit -and ($top3Labels | Where-Object { $f.Title.StartsWith($_ + (Msg '：' ':')) })) { $full.Add('  ' + (Get-PccShort $f.Who 220)) }
    else {
        if ($f.Why) { $full.Add((Msg '  原因：' '  Why: ') + (Get-PccShort $f.Why 200)) }
        # commit 結論的建議包含前三大來源各自的做法，不截斷
        if ($f.Advice) { $full.Add((Msg '  建議：' '  Advice: ') + (Get-PccShort $f.Advice $(if ($f.Kind -eq 'commit') { 1200 } else { 360 }))) }
    }
    if ($cautionLine) { $full.Add($cautionLine) }
    $short = @($title); if ($cautionLine) { $short += $cautionLine }
    $blocks.Add([pscustomobject]@{ Full = @($full); Short = $short })
}
$sysLines = New-Object System.Collections.Generic.List[string]
$listsTxt = if ($lists.status -eq 'ok') { Msg "Standby $(& $S $lists.standbyBytes)、Modified $(& $S $lists.modifiedBytes)" "Standby $(& $S $lists.standbyBytes), Modified $(& $S $lists.modifiedBytes)" } else { Msg 'Standby／Modified 無法取得' 'Standby/Modified unavailable' }
$sysLines.Add((Msg "系統：實體 $(& $S $ramTotal)，可用 $(& $S $ramAvail)；已認可 $commitTxt（$commitPct%）；$listsTxt；壓縮記憶體 $(if ($null -ne $compressedWs) { & $S $compressedWs } else { '—' })；集區 分頁 $(if ($null -ne $pagedPool) { & $S $pagedPool } else { '—' })／非分頁 $(if ($null -ne $nonPagedPool) { & $S $nonPagedPool } else { '—' })" "System: RAM $(& $S $ramTotal), available $(& $S $ramAvail); commit $commitTxt ($commitPct%); $listsTxt; compressed $(if ($null -ne $compressedWs) { & $S $compressedWs } else { '-' }); pools paged $(if ($null -ne $pagedPool) { & $S $pagedPool } else { '-' }) / non-paged $(if ($null -ne $nonPagedPool) { & $S $nonPagedPool } else { '-' })"))
foreach ($pf in $pageFiles) { $sysLines.Add((Msg "分頁檔 $($pf.Path)：配置 $(& $S $pf.AllocatedBytes)，使用中 $(& $S $pf.CurrentUsageBytes)，尖峰 $(& $S $pf.PeakUsageBytes)，$(if ($pf.SystemManaged) { '系統管理' } else { '自訂大小' })" "Page file $($pf.Path): allocated $(& $S $pf.AllocatedBytes), in use $(& $S $pf.CurrentUsageBytes), peak $(& $S $pf.PeakUsageBytes), $(if ($pf.SystemManaged) { 'system managed' } else { 'custom size' })")) }
$blocks.Add([pscustomobject]@{ Full = @($sysLines); Short = @() })
$appLines = New-Object System.Collections.Generic.List[string]
$appLines.Add((Msg "應用程式（依 Private Bytes，子程序已歸到根應用）：" "Applications (by Private Bytes, child processes grouped under their root app):"))
foreach ($a in ($userApps | Select-Object -First 8)) {
    $flag = @(); if ($a.Agent) { $flag += 'agent' }; if ($a.DevServer) { $flag += 'dev' }; if ($a.Service) { $flag += 'service' }
    $appLines.Add(("  {0}  x{1}  Private {2}  WS {3}  Handles {4}{5}" -f (Get-PccShort $a.Label 40), $a.Processes, (& $S $a.PrivateBytes), (& $S $a.WorkingSetBytes), $a.Handles, $(if ($flag.Count) { "  [$($flag -join ',')]" } else { '' })))
}
$blocks.Add([pscustomobject]@{ Full = @($appLines); Short = @() })
if ($orphans.Count) {
    $oLines = New-Object System.Collections.Generic.List[string]
    $oLines.Add((Msg "父程序已結束的程序（前 6 個）：" "Processes whose parent exited (top 6):"))
    foreach ($o in ($orphans | Select-Object -First 6)) { $oLines.Add(("  {0} PID {1}  {2}  {3}  {4}" -f $o.Name, $o.Pid, $o.Start, (& $S $o.SubtreePrivateBytes), $(if ($o.LikelyTool) { $o.LikelyTool } else { Msg '來源不明' 'source unknown' }))) }
    $blocks.Add([pscustomobject]@{ Full = @($oLines); Short = @() })
}
if ($growing.Count) {
    $gLines = New-Object System.Collections.Generic.List[string]
    $gLines.Add((Msg '持續成長的程序：' 'Growing processes:'))
    foreach ($g in ($growing | Select-Object -First 5)) { $gLines.Add(("  {0} PID {1}  Private {2} (+{3} MB/min)  Handles {4} (+{5}/min)" -f $g.Name, $g.Pid, (& $S $g.PrivateBytes), $g.PrivateMBPerMin, $g.Handles, $g.HandlesPerMin)) }
    $blocks.Add([pscustomobject]@{ Full = @($gLines); Short = @() })
} elseif ($SampleSeconds -le 0) { $blocks.Add([pscustomobject]@{ Full = @((Msg '沒有做洩漏取樣（-SampleSeconds 0）。' 'Leak sampling skipped (-SampleSeconds 0).')); Short = @() }) }
$footer = Msg "完整資料：$(Hide-PccUser (Join-Path $SessionDir 'memory.json'))" "Full data: $(Hide-PccUser (Join-Path $SessionDir 'memory.json'))"
$more = Msg '…（其餘內容見 memory.json）' '... (see memory.json for the rest)'
$limit = 4900
$used = $header.Length + 1 + $footer.Length + 1 + $more.Length + 1
$outLines = New-Object System.Collections.Generic.List[string]; $outLines.Add($header)
$cut = $false
foreach ($b in $blocks) {
    $placed = $false
    foreach ($cand in @(, $b.Full) + @(, $b.Short)) {
        if (-not $cand.Count) { continue }
        $len = 0; foreach ($l in $cand) { $len += $l.Length + 1 }
        if ($used + $len -le $limit) { foreach ($l in $cand) { $outLines.Add($l) }; $used += $len; $placed = $true; break }
    }
    if (-not $placed) { $cut = $true; break }
}
if ($cut) { $outLines.Add($more) }
$outLines.Add($footer)
$outLines
# 逾時的查詢仍在背景執行，Dispose 會等它結束；只在已完成時釋放
if ($lists.status -ne 'timeout') { try { $counterPs.Dispose() } catch { } }
$global:LASTEXITCODE = 0
