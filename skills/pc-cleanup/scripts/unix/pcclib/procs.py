"""程序清單：Linux 讀 /proc，macOS 用 ps。只讀取，不送任何訊號。"""
from __future__ import annotations

import os
import re
from dataclasses import dataclass, field

from .common import IS_LINUX, text_safe
from .fsutil import fold

STOP_NAMES = {"systemd", "init", "launchd", "kthreadd", "kernel_task", "login", "sshd", "sshd-session", "gnome-shell", "gnome-session-b",
              "plasmashell", "kwin_wayland", "kwin_x11", "xfce4-session", "lightdm", "gdm3", "gdm", "sddm", "loginwindow", "WindowServer",
              "containerd-shim", "containerd-shim-runc-v2", "(sd-pam)", "Finder", "Dock", "cron", "crond"}
SHELL_NAMES = {"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "sudo", "su", "env", "nohup", "timeout", "time", "xargs", "setsid",
               "tmux", "tmux: server", "screen", "script", "gnome-terminal-", "gnome-terminal-server", "konsole", "xterm", "alacritty", "kitty",
               "wezterm-gui", "Terminal", "iTerm2", "ghostty", "ptyxis", "ptyxis-agent", "kgx"}


@dataclass
class Proc:
    pid: int
    ppid: int
    uid: int
    name: str
    exe: str = ""
    cmd: object = ""      # Linux：參數陣列；macOS：一行文字
    start: float = 0.0
    rss: int = 0
    private: int = 0      # Linux：RssAnon + VmSwap；macOS 沒有不需權限的對應數字，用 RSS
    threads: int = 0
    cpu: float = 0.0      # 累計 CPU 秒數
    root: "Proc | None" = field(default=None, repr=False)

    @property
    def app(self) -> str:
        """顯示用的程式名稱。macOS 的 .app 取最外層套件名稱。"""
        m = re.search(r"/([^/]+)\.app/", self.exe)
        return m.group(1) if m else self.name


def is_stop(name: str) -> bool:
    """系統層的上層程序：往上找應用程式時停在這裡。WSL 的 init 會改名成 init-systemd(...)、Relay(...)。"""
    return name in STOP_NAMES or name.startswith(("init(", "init-systemd", "Relay(", "SessionLeader"))


def _read(path: str) -> bytes:
    with open(path, "rb") as f:
        return f.read()


def _linux_proc(pid: int, hz: int, btime: float) -> Proc | None:
    base = f"/proc/{pid}/"
    try:
        raw = os.fsdecode(_read(base + "stat"))
        rest = raw[raw.rindex(")") + 2:].split(" ")  # 程式名稱可能含空白與括號，從最後一個 ) 往後切
        status = {}
        for line in os.fsdecode(_read(base + "status")).split("\n"):
            k, _, v = line.partition(":")
            status[k] = v.strip()
        name = raw[raw.index("(") + 1:raw.rindex(")")]
    except (OSError, ValueError):
        return None

    def kb(key: str) -> int:
        m = re.match(r"\d+", status.get(key, ""))
        return int(m.group(0)) * 1024 if m else 0

    try:
        cmd = [os.fsdecode(x) for x in _read(base + "cmdline").rstrip(b"\0").split(b"\0")]
    except OSError:
        cmd = []
    try:
        exe = os.readlink(base + "exe")
    except OSError:
        exe = ""
    base_exe = os.path.basename(exe.replace(" (deleted)", ""))
    # Node.js 等會把主執行緒改名；核心又只留 15 個位元組：這兩種情況用執行檔的名稱
    if base_exe and (name in ("MainThread", "Main_Thread", "Main Thread") or (len(name) == 15 and base_exe.startswith(name))):
        name = base_exe
    return Proc(pid=pid, ppid=int(rest[1]), uid=int(status.get("Uid", "0").split()[0]), name=name, exe=exe,
                cmd=cmd if cmd != [""] else [], start=btime + int(rest[19]) / hz, rss=kb("VmRSS"),
                private=kb("RssAnon") + kb("VmSwap"), threads=int(rest[17]), cpu=(int(rest[11]) + int(rest[12])) / hz)


def _parse_time(s: str) -> float:
    """ps 的累計時間：[[天-]時:]分:秒[.百分秒]"""
    days, _, rest = s.rpartition("-")
    try:
        t = 0.0
        for part in rest.split(":"):
            t = t * 60 + float(part)
        return t + (int(days) * 86400 if days else 0)
    except ValueError:
        return 0.0


def _mac_list(runner) -> list[Proc]:
    import time
    a = runner.run(["/bin/ps", "-axww", "-o", "pid=,ppid=,uid=,rss=,etime=,time=,comm="], timeout=30)
    b = runner.run(["/bin/ps", "-axww", "-o", "pid=,args="], timeout=30)
    if not a.ok:
        raise OSError("ps failed")
    args = {}
    for line in b.out.split("\n"):
        m = re.match(r"^\s*(\d+)\s(.*)$", line)
        if m:
            args[int(m.group(1))] = m.group(2).strip()
    res, now = [], time.time()
    for line in a.out.split("\n"):
        f = line.split(None, 6)
        if len(f) < 7 or not f[0].isdigit():
            continue
        exe = f[6].strip()
        rss = int(f[3]) * 1024
        res.append(Proc(pid=int(f[0]), ppid=int(f[1]), uid=int(f[2]), name=os.path.basename(exe) or exe, exe=exe, cmd=args.get(int(f[0]), ""),
                        start=now - _parse_time(f[4]), rss=rss, private=rss, cpu=_parse_time(f[5])))
    return res


def list_procs(runner) -> list[Proc]:
    """列出程序。整個清單都取不到時丟出 OSError（呼叫端要當成「無法確認」，不是「沒有在執行」）。"""
    if not IS_LINUX:
        return _mac_list(runner)
    hz = os.sysconf("SC_CLK_TCK")
    btime = 0.0
    for line in _read("/proc/stat").decode("ascii", "replace").split("\n"):
        if line.startswith("btime "):
            btime = float(line.split()[1])
    res = [p for p in (_linux_proc(int(n), hz, btime) for n in os.listdir("/proc") if n.isdigit()) if p]
    if not res:
        raise OSError("no readable process in /proc")
    return res


def assign_roots(procs: list[Proc]) -> None:
    """把子程序歸到根應用：往上找到系統層程序前，最上層的非 shell 程序；整條鏈都是 shell 時取最上層。"""
    by_pid = {p.pid: p for p in procs}
    for p in procs:
        cur, top, top_app, depth = p, p, None, 0
        while cur and depth < 64 and cur.pid > 1 and not is_stop(cur.name):
            top = cur
            if cur.name.lstrip("-") not in SHELL_NAMES:
                top_app = cur
            parent = by_pid.get(cur.ppid)
            # 父程序比子程序晚啟動：PID 被重新使用，不是真的父程序
            cur = parent if parent and parent is not cur and parent.start <= cur.start + 1.5 else None
            depth += 1
        p.root = top_app or top


def running(procs: list[Proc], names: list[str]) -> list[str]:
    """指定的程式名稱中，哪些正在執行。比對程式名稱、執行檔名稱與 macOS 的 .app 名稱（不分大小寫）。"""
    want = {}
    for n in names:
        base = os.path.basename(n.strip())
        if base:
            want[fold(base[:-4] if base.lower().endswith(".app") else base)] = base
    found = set()
    for p in procs:
        argv0 = p.cmd[0] if isinstance(p.cmd, list) and p.cmd else ""
        have = {fold(p.name), fold(os.path.basename(p.exe.replace(" (deleted)", ""))), fold(os.path.basename(argv0)), fold(p.app)}
        for k, label in want.items():
            # /proc 的程式名稱最多 15 個位元組
            if k in have or (IS_LINUX and len(k.encode("utf-8", "surrogateescape")) > 15
                             and k.encode("utf-8", "surrogateescape")[:15] == fold(p.name).encode("utf-8", "surrogateescape")):
                found.add(label)
    return sorted(found)


class Usage:
    """哪些程序的工作目錄、執行檔或命令列在某個資料夾裡（推測「正在使用」）。讀不到的程序不會被偵測到。"""

    def __init__(self, procs: list[Proc], runner):
        by_pid = {p.pid: p for p in procs}
        me, cur = {os.getpid()}, by_pid.get(os.getppid())
        # 自己和所有上層（執行這支腳本的 shell、agent）不算：它們的命令列裡本來就有要處理的路徑
        while cur and cur.pid not in me:
            me.add(cur.pid)
            cur = by_pid.get(cur.ppid)
        self.procs = [p for p in procs if p.pid not in me]
        self.cwd: dict[int, str] = {}
        if IS_LINUX:
            for p in self.procs:
                try:
                    self.cwd[p.pid] = os.readlink(f"/proc/{p.pid}/cwd")
                except OSError:
                    pass
        else:
            r = runner.run(["/usr/sbin/lsof", "-nPw", "-a", "-d", "cwd", "-u", str(os.getuid()), "-Fpn"], timeout=30)
            pid = 0
            for line in r.out.split("\n"):
                if line.startswith("p") and line[1:].isdigit():
                    pid = int(line[1:])
                elif line.startswith("n/"):
                    self.cwd[pid] = line[1:]

    def users_of(self, path: str, project: str | None = None, kinds: tuple = ("cwd", "exe", "cmd", "project"), limit: int | None = None) -> list[tuple[Proc, str]]:
        """回傳（程序, 原因代碼 cwd／exe／cmd／project）。只回傳 kinds 裡的原因；預設不設上限，limit 只用在顯示。"""
        res = []
        pre = path.rstrip("/") + "/"
        for p in self.procs:
            cwd = self.cwd.get(p.pid, "")
            why = None
            if cwd == path or cwd.startswith(pre):
                why = "cwd"
            elif p.exe.startswith(pre):
                why = "exe"
            else:
                text = "\0".join(p.cmd) if isinstance(p.cmd, list) else str(p.cmd)
                if path in text and re.search(re.escape(path) + r"(?=$|[/\"'\s;:,\0])", text):
                    why = "cmd"
                elif project and (cwd == project or cwd.startswith(project.rstrip("/") + "/")):
                    why = "project"
            if why in kinds:
                res.append((p, why))
                if limit and len(res) >= limit:
                    break
        return res


def describe(p: Proc) -> str:
    return f"{text_safe(p.app)} (PID {p.pid})"
