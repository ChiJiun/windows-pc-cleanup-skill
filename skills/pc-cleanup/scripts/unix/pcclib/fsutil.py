"""檔案系統：掛載點、路徑解析、唯讀走訪與大小計算。

原則：不跟進符號連結、不跨到其他掛載點、不碰網路與 FUSE 檔案系統、同一次計算中硬連結只算一次、
大小用實際占用（st_blocks）。
"""
from __future__ import annotations

import errno
import os
import re
import stat
import subprocess
import time
import unicodedata
from dataclasses import dataclass, field

from .common import IS_LINUX, IS_MAC

# 白名單：只有這些檔案系統算「本機」。NFS、SMB、FUSE、9p（WSL 的 /mnt/<磁碟>）、proc、sysfs 等都不在裡面
LOCAL_FS = frozenset((
    "ext2", "ext3", "ext4", "xfs", "btrfs", "f2fs", "zfs", "bcachefs", "jfs", "reiserfs", "nilfs2", "ecryptfs",
    "overlay", "tmpfs", "vfat", "msdos", "exfat", "ntfs3", "apfs", "hfs", "hfsplus",
))
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
SF_DATALESS = 0x40000000  # macOS：內容只在雲端（iCloud 等），開啟或列舉會觸發下載


def fold(name: str) -> str:
    """不分大小寫、不分 Unicode 組合方式（NFC／NFD）的比對鍵。"""
    n = unicodedata.normalize("NFD", name)
    return unicodedata.normalize("NFD", n.casefold())


def is_under(child: str, parent: str) -> bool:
    """字面上 child 等於 parent 或在它底下（比對完整的路徑段）。"""
    parent = parent.rstrip("/")
    return child == parent or child.startswith(parent + "/") or parent == ""


# ---- 掛載點 ----

@dataclass
class Mount:
    point: str
    fstype: str
    source: str = ""
    options: str = ""
    dev: str = ""      # Linux：major:minor
    root: str = "/"    # Linux：這個掛載點對應到檔案系統裡的哪個資料夾（bind mount、btrfs 子磁碟區不是 /）

    @property
    def local(self) -> bool:
        if self.fstype not in LOCAL_FS:
            return False
        return "local" in self.options.split(",") if IS_MAC else True


def _unescape(s: str) -> str:
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), s)


def parse_mountinfo(text: str) -> list[Mount]:
    """Linux 的 /proc/self/mountinfo（proc_pid_mountinfo(5)）。"""
    res = []
    for line in text.split("\n"):
        left, sep, right = line.partition(" - ")
        a, b = left.split(" "), right.split(" ")
        if not sep or len(a) < 6 or len(b) < 2:
            continue
        res.append(Mount(point=_unescape(a[4]), fstype=b[0], source=_unescape(b[1]), options=a[5], dev=a[2], root=_unescape(a[3])))
    return res


def parse_mac_mount(text: str) -> list[Mount]:
    """macOS 的 /sbin/mount：<來源> on <掛載點> (<類型>, <選項>, ...)。"""
    res = []
    for line in text.split("\n"):
        m = re.match(r"^(.*?) on (/.*) \(([^()]*)\)$", line)
        if m:
            opts = [x.strip() for x in m.group(3).split(",")]
            res.append(Mount(point=m.group(2), fstype=opts[0], source=m.group(1), options=",".join(opts[1:])))
    return res


class MountTable:
    def __init__(self, mounts: list[Mount]):
        self.mounts = mounts
        self._by_point = {}
        for m in mounts:  # 同一個位置掛載多次時，以最後一個為準
            self._by_point[self._key(m.point)] = m
        self._names = {self._key(os.path.basename(m.point.rstrip("/"))) for m in mounts}

    @staticmethod
    def _key(p: str) -> str:
        return fold(p) if IS_MAC else p

    @classmethod
    def load(cls) -> "MountTable":
        if IS_LINUX:
            with open("/proc/self/mountinfo", "rb") as f:
                mounts = parse_mountinfo(os.fsdecode(f.read()))
        else:
            r = subprocess.run(["/sbin/mount"], stdin=subprocess.DEVNULL, capture_output=True, timeout=20, check=True,
                               env={"LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"})
            mounts = parse_mac_mount(os.fsdecode(r.stdout))
        if not any(m.point == "/" for m in mounts):
            raise OSError(errno.EIO, "mount table has no root")
        return cls(mounts)

    def is_point(self, path: str) -> bool:
        base = path.rpartition("/")[2]
        if base and self._key(base) not in self._names:
            return False
        return self._key(path) in self._by_point

    def find(self, path: str) -> Mount:
        """這個路徑（字面上）落在哪個掛載點。"""
        p = path
        while True:
            m = self._by_point.get(self._key(p))
            if m:
                return m
            if p == "/":
                raise KeyError(path)
            p = os.path.dirname(p)

    def inside(self, path: str) -> list[str]:
        """在這個資料夾底下（不含本身）的掛載點。"""
        k = self._key(path).rstrip("/") + "/"
        return [m.point for key, m in self._by_point.items() if key.startswith(k) and key != "/"]

    def aliases(self, path: str) -> list[str]:
        """同一個位置經由其他掛載點（bind mount、btrfs 子磁碟區）的路徑。只做字串計算，不碰檔案系統。"""
        if not IS_LINUX:
            return []
        m = self.find(path)
        rel = path[len(m.point.rstrip("/")):]
        inner = (m.root.rstrip("/") + rel) or "/"
        res = []
        for o in self._by_point.values():
            if o is m or o.dev != m.dev or not is_under(inner, o.root):
                continue
            alt = o.point.rstrip("/") + inner[len(o.root.rstrip("/")):]
            if alt and alt != path:
                res.append(alt)
        return res


class ResolveError(Exception):
    def __init__(self, code: str, path: str):
        super().__init__(f"{code}: {path}")
        self.code, self.path = code, path  # code：missing、not-local、unreadable、loop


def resolve_local(path: str, mounts: MountTable) -> str:
    """逐層解析符號連結，回傳實際位置。每一層都先看它在哪個掛載點，不是本機檔案系統就停止，不會去碰網路磁碟。"""
    todo = [p for p in path.split("/") if p][::-1]
    cur, links = "/", 0
    while todo:
        name = todo.pop()
        if name == ".":
            continue
        if name == "..":
            cur = os.path.dirname(cur)
            continue
        nxt = cur.rstrip("/") + "/" + name
        if not mounts.find(nxt).local:
            raise ResolveError("not-local", nxt)
        try:
            st = os.lstat(nxt)
            if not stat.S_ISLNK(st.st_mode):
                cur = nxt
                continue
            target = os.readlink(nxt)
        except FileNotFoundError:
            raise ResolveError("missing", nxt)
        except NotADirectoryError:
            raise ResolveError("missing", nxt)
        except OSError:
            raise ResolveError("unreadable", nxt)
        links += 1
        if links > 40:
            raise ResolveError("loop", path)
        if target.startswith("/"):
            cur = "/"
        todo.extend([p for p in target.split("/") if p][::-1])
    return cur


# ---- 大小計算 ----

@dataclass
class Tally:
    """檔案大小合計。bytes 是實際占用（st_blocks × 512）；硬連結只算一次。"""
    bytes: int = 0
    apparent: int = 0
    files: int = 0
    old_bytes: int = 0
    old_files: int = 0
    newest: float = 0.0
    _links: dict = field(default_factory=dict)

    def add(self, st: os.stat_result, cut: float | None = None) -> int:
        """加入一個檔案，回傳這次實際新增的大小（重複的硬連結是 0）。"""
        self.files += 1
        self.newest = max(self.newest, st.st_mtime)
        size = st.st_blocks * 512
        if st.st_nlink > 1:
            rec = self._links.get((st.st_dev, st.st_ino))
            if rec:
                rec[0] += 1
                return 0
            self._links[(st.st_dev, st.st_ino)] = [1, st.st_nlink, size]
        self.bytes += size
        self.apparent += st.st_size
        if cut is not None and file_age_time(st) < cut:
            self.old_bytes += size
            self.old_files += 1
        return size

    @property
    def shared(self) -> int:
        """還有硬連結在別處的大小：只刪這裡不會釋放。"""
        return sum(size for seen, nlink, size in self._links.values() if seen < nlink)

    @property
    def reclaimable(self) -> int:
        return self.bytes - self.shared


def file_age_time(st: os.stat_result) -> float:
    """判斷「多久沒動」用的時間：內容修改（mtime）與中繼資料變更（ctime）取較新的。

    解壓縮或複製時常保留很舊的 mtime，但檔案其實剛放進來；ctime 會是放進來的時間。
    """
    return max(st.st_mtime, st.st_ctime)


def is_dataless(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & SF_DATALESS)


@dataclass
class WalkStats:
    dirs: int = 0
    errors: int = 0
    links: int = 0
    mounts: int = 0
    dataless: int = 0
    truncated: bool = False
    samples: list = field(default_factory=list)

    def fail(self, path: str) -> None:
        self.errors += 1
        if len(self.samples) < 20:
            self.samples.append(path)


def list_dir(path: str, mounts: MountTable, stats: WalkStats, root_dev: int | None):
    """列舉一個資料夾，回傳（子資料夾, 檔案），每一項是（名稱, lstat 結果）。讀不到時回傳 None。

    連結、其他掛載點、只在雲端的資料夾都只計數、不進入。
    """
    try:
        fd = os.open(path, DIR_FLAGS)
    except OSError as e:
        if e.errno not in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):
            stats.fail(path)
        return None
    dirs, files = [], []
    try:
        if root_dev is not None and os.fstat(fd).st_dev != root_dev:
            stats.mounts += 1
            return None
        stats.dirs += 1
        with os.scandir(fd) as it:
            for e in it:
                if mounts.is_point(path.rstrip("/") + "/" + e.name):
                    stats.mounts += 1
                    continue
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    stats.errors += 1
                    continue
                mode = st.st_mode
                if stat.S_ISLNK(mode):
                    stats.links += 1
                elif stat.S_ISDIR(mode):
                    if is_dataless(st):
                        stats.dataless += 1
                    elif root_dev is not None and st.st_dev != root_dev:
                        stats.mounts += 1
                    else:
                        dirs.append((e.name, st))
                elif stat.S_ISREG(mode):
                    if is_dataless(st):
                        stats.dataless += 1
                    files.append((e.name, st))
    except OSError:
        stats.fail(path)
    finally:
        os.close(fd)
    return dirs, files


def walk(root: str, mounts: MountTable, stats: WalkStats, deadline: float | None = None, max_depth: int | None = None):
    """深度優先走訪，逐一產生（路徑, 深度, 子資料夾, 檔案）。呼叫端可以從「子資料夾」清單移除不想進入的項目。"""
    try:
        root_dev = os.lstat(root).st_dev
    except OSError:
        stats.fail(root)
        return
    stack = [(root, 0)]
    while stack:
        if deadline and time.monotonic() > deadline:
            stats.truncated = True
            return
        path, depth = stack.pop()
        listed = list_dir(path, mounts, stats, root_dev)
        if listed is None:
            continue
        dirs, files = listed
        yield path, depth, dirs, files
        if max_depth is None or depth < max_depth:
            base = path.rstrip("/")
            stack.extend((base + "/" + n, depth + 1) for n, _ in dirs)


def measure(path: str, mounts: MountTable, cut: float | None = None, deadline: float | None = None,
            stats: WalkStats | None = None) -> tuple[Tally, WalkStats]:
    """計算一個檔案或資料夾的實際占用。path 必須是已解析的實際位置。"""
    stats = stats or WalkStats()
    tally = Tally()
    try:
        st = os.lstat(path)
    except OSError:
        stats.fail(path)
        return tally, stats
    if stat.S_ISREG(st.st_mode):
        tally.add(st, cut)
        return tally, stats
    if stat.S_ISDIR(st.st_mode):
        for _p, _d, _dirs, files in walk(path, mounts, stats, deadline):
            for _n, fst in files:
                tally.add(fst, cut)
    return tally, stats


def exists(path: str) -> bool:
    return os.path.lexists(path)


def child_names(path: str) -> list[str]:
    """資料夾裡的名稱；讀不到時是空清單。path 必須在本機檔案系統上。"""
    try:
        return sorted(os.listdir(path))
    except OSError:
        return []


# ---- 磁碟容量 ----

def disks(mounts: MountTable) -> list[dict]:
    """本機磁碟的容量。同一個檔案系統（bind mount、btrfs 子磁碟區、同一個 APFS 容器）只列一次。"""
    res, seen = [], set()
    for m in sorted(mounts._by_point.values(), key=lambda x: (x.point != "/", len(x.point))):
        if not m.local or m.fstype == "tmpfs" or (m.fstype == "overlay" and m.point != "/"):
            continue
        if IS_MAC and m.point != "/" and not m.point.startswith("/Volumes/"):
            continue  # /System/Volumes/* 和 / 在同一個容器，共用可用空間
        try:
            v = os.statvfs(m.point)
        except OSError:
            continue
        if not v.f_blocks:
            continue
        # APFS 的裝置名稱 diskNsM：同一個 diskN 就是同一個容器
        ident = re.sub(r"(disk\d+)s.*", r"\1", m.source) if IS_MAC else (m.dev if m.fstype != "btrfs" else m.source)
        if ident in seen:
            continue
        seen.add(ident)
        res.append({"Drive": m.point, "Label": m.source, "FileSystem": m.fstype,
                    "SizeBytes": v.f_blocks * v.f_frsize, "FreeBytes": v.f_bavail * v.f_frsize,
                    "InodesTotal": v.f_files, "InodesFree": v.f_favail})
    return res


def disable_dataless_download() -> bool:
    """macOS：要求系統在這個程序存取「只在雲端」的檔案或資料夾時回報錯誤，而不是下載（setiopolicy_np）。"""
    if not IS_MAC:
        return True
    try:
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        # IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES = 3、IOPOL_SCOPE_PROCESS = 0、..._OFF = 1（xnu bsd/sys/resource.h）
        return libc.setiopolicy_np(3, 0, 1) == 0
    except (OSError, AttributeError):
        return False
