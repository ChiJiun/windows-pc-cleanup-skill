"""scan-system-items：系統層的大型項目。唯讀；全部是 C 類，只列大小與給使用者自己執行的官方指令。

這支腳本不執行 sudo。讀不到的項目標示 needs-admin，並附上使用者可以自己查看的指令。
"""
from __future__ import annotations

import glob
import os
import platform
import re
import shlex

from .common import IS_LINUX, fmt_size, is_root, now_iso, out, pad, save_json
from .ctx import Ctx
from .fsutil import measure
from .i18n import msg


class Items:
    def __init__(self, ctx: Ctx):
        self.ctx, self.rows = ctx, []

    def add(self, id_: str, name: str, path: str, size: int | None, status: str, measure_: str, method: str, note: str = "", admin: str = "", extra: dict | None = None) -> None:
        self.rows.append({"Id": id_, "Name": name, "Path": path, "Bytes": size, "Status": status, "Measure": measure_, "Risk": "C", "Method": method,
                          "Note": note, "AdminSteps": admin, "Extra": extra or {}})

    def folder(self, id_: str, name: str, paths: list[str], method: str, note: str = "", extra: dict | None = None) -> None:
        """量一個或多個資料夾（或檔案）的實際占用。全部不存在時不列出。"""
        size, bad, found = 0, 0, []
        for p in paths:
            real = self.ctx.real(p)
            if not real:
                if os.path.lexists(p):
                    found.append(p)
                    bad += 1
                continue
            tally, st = measure(real, self.ctx.mounts)
            found.append(p)
            size += tally.bytes
            bad += st.errors
        if not found:
            return
        status = "ok" if not bad else ("partial" if size else "needs-admin")
        admin = "" if status == "ok" else "sudo du -shx " + " ".join(shlex.quote(p) for p in found)
        self.add(id_, name, found[0] if len(found) == 1 else ", ".join(found), size or (None if bad else 0), status, "lower-bound" if bad else "measured",
                 method, note, admin, extra)


def snap_old_revisions(ctx: Ctx) -> tuple[list[str], int]:
    """舊的 snap 版本：/var/lib/snapd/snaps/<名稱>_<版本>.snap 裡，不是 /snap/<名稱>/current 指到的那些。不執行 snap。"""
    old, size = [], 0
    for f in sorted(glob.glob("/var/lib/snapd/snaps/*.snap")):
        name, _, rev = os.path.basename(f)[:-5].rpartition("_")
        cur = next((os.readlink(p) for p in (f"/snap/{name}/current", f"/var/lib/snapd/snap/{name}/current") if os.path.islink(p)), None)
        if cur and rev != os.path.basename(cur):
            try:
                size += os.lstat(f).st_blocks * 512
            except OSError:
                continue
            old.append(f"{name} {rev}")
    return old, size


def version_key(v: str) -> list:
    return [(0, int(x)) if x.isdigit() else (1, x) for x in re.findall(r"\d+|[a-z]+", v.lower())]


def old_kernels(running: str, boot: str = "/boot") -> list[str]:
    """/boot 裡不是正在執行、也不是最新的核心版本。只提示。"""
    try:
        vers = [n[8:] for n in os.listdir(boot) if n.startswith("vmlinuz-") and "rescue" not in n]
    except OSError:
        return []
    vers = sorted({v for v in vers if version_key(v)}, key=version_key)
    return [v for v in vers if v != running and v != vers[-1]]


def _linux(ctx: Ctx, it: Items) -> None:
    pkg = [
        ("apt-cache", msg("APT 下載的套件檔", "APT package files"), ["/var/cache/apt/archives"], "sudo apt-get clean"),
        ("dnf-cache", msg("DNF 快取", "DNF cache"), ["/var/cache/dnf", "/var/cache/libdnf5", "/var/cache/yum"], "sudo dnf clean all"),
        ("pacman-cache", msg("pacman 套件快取", "pacman package cache"), ["/var/cache/pacman/pkg"], "sudo paccache -r"),
        ("zypper-cache", msg("zypper 快取", "zypper cache"), ["/var/cache/zypp"], "sudo zypper clean"),
    ]
    notes = {"pacman-cache": msg("paccache 在 pacman-contrib 套件裡，預設保留最近 3 個版本；舊版可用來降級", "paccache is in the pacman-contrib package and keeps the last 3 versions by default; old versions allow downgrades")}
    for id_, name, paths, cmd in pkg:
        it.folder(id_, name, paths, cmd, notes.get(id_, msg("需要時會重新下載", "downloaded again when needed")))
    it.folder("journald", msg("systemd 日誌", "systemd journal"), ["/var/log/journal"], "sudo journalctl --vacuum-time=2weeks",
              msg("只會刪已封存的日誌檔；正在排查問題時先保留。用量也可以用 journalctl --disk-usage 看", "only archived journal files are removed; keep them while investigating a problem. journalctl --disk-usage also shows the size"))
    old, size = snap_old_revisions(ctx)
    if old:
        it.add("snap-old", msg("舊的 snap 版本", "Old snap revisions"), "/var/lib/snapd/snaps", size, "ok", "measured",
               msg("sudo snap remove <名稱> --revision=<版本>；或 sudo snap set system refresh.retain=2 減少保留數量", "sudo snap remove <name> --revision=<revision>; or sudo snap set system refresh.retain=2 to keep fewer"),
               msg("snap 會自動保留舊版以便還原；不要直接刪檔案", "snap keeps old revisions for rollback; do not delete the files directly"), extra={"revisions": old})
    it.folder("flatpak", msg("Flatpak 程式與 runtime", "Flatpak apps and runtimes"), ["/var/lib/flatpak", os.path.join(ctx.home, ".local/share/flatpak")], "flatpak uninstall --unused",
              msg("這是全部的大小，不是可以清掉的大小；指令會先列出沒有程式使用的 runtime 再詢問", "this is the total, not what can be freed; the command lists unused runtimes and asks first"))
    it.folder("coredump", msg("程式當機記錄（core dump）", "Core dumps"), ["/var/lib/systemd/coredump", "/var/crash"],
              msg("systemd 會自動刪除較舊的檔案；先用 coredumpctl list 看有沒有需要的", "systemd removes older files automatically; run coredumpctl list first to see whether any is needed"),
              msg("找程式當機原因要用；內容可能含記憶體裡的個人資料", "needed to find why programs crashed; may contain personal data from memory"))
    kernels = old_kernels(platform.release())
    if kernels:
        real = [p for v in kernels for p in glob.glob(f"/boot/*-{glob.escape(v)}") + glob.glob(f"/lib/modules/{glob.escape(v)}")]
        it.folder("old-kernels", msg("舊的 Linux 核心", "Old Linux kernels"), real, msg("Debian／Ubuntu：sudo apt autoremove --purge；Fedora：sudo dnf remove --oldinstallonly", "Debian/Ubuntu: sudo apt autoremove --purge; Fedora: sudo dnf remove --oldinstallonly"),
                  msg("只提示。至少保留目前的和一個可以開機的舊版；不要手動刪 /boot 的檔案", "information only. Keep the current one and one older bootable kernel; never delete files in /boot by hand"), {"versions": kernels, "running": platform.release()})
    it.folder("system-logs", msg("其他系統紀錄檔", "Other system logs"), [p for p in glob.glob("/var/log/*") if p != "/var/log/journal"],
              msg("由 logrotate 自動輪替；特別大時先找出是哪個服務在寫", "rotated by logrotate; if unusually large, find which service writes it"))
    for r in it.rows:
        if r["Id"] == "system-logs":
            r.update(Path="/var/log", AdminSteps="sudo du -shx /var/log" if r["AdminSteps"] else "")
    it.folder("docker-data", msg("Docker 資料", "Docker data"), ["/var/lib/docker"], msg("docker system df 看用量，docker system prune 清理（會刪除停止的容器）", "docker system df shows usage; docker system prune cleans it (removes stopped containers)"))
    try:
        with open("/proc/swaps", encoding="utf-8", errors="replace") as f:
            files = [x.split()[0] for x in f.read().split("\n")[1:] if " file " in x.replace("\t", " ")]
    except OSError:
        files = []
    if files:
        it.folder("swap", msg("交換檔", "Swap file"), files, msg("不要刪；要調整大小請照發行版的文件", "do not delete; to resize, follow your distribution's documentation"), msg("只供參考", "for information only"))


def parse_snapshots(text: str) -> list[str]:
    return re.findall(r"com\.apple\.TimeMachine\.\S+", text)


def _mac(ctx: Ctx, it: Items) -> None:
    r = ctx.runner.run(["/usr/bin/tmutil", "listlocalsnapshots", "/"], timeout=30)
    snaps = parse_snapshots(r.out)
    if r.ok and snaps:
        it.add("tm-snapshots", msg("Time Machine 本機快照", "Time Machine local snapshots"), "/", None, "ok", "reported",
               msg("macOS 會自動刪除（保留約 24 小時，空間不足時更早）；要立即移除：系統設定 > 一般 > 時光機 > 選項，把備份頻率暫時改成「手動」",
                   "macOS removes them automatically (kept about 24 hours, sooner when space is low); to remove now, set the backup frequency to Manually in System Settings > General > Time Machine > Options"),
               msg("macOS 沒有提供每個快照的大小；這也是「刪了檔案但空間沒變多」的常見原因", "macOS does not report the size of each snapshot; this is a common reason why deleting files does not free space"), extra={"snapshots": snaps})
    keep = msg("不要刪；由 macOS 管理", "do not delete; managed by macOS")
    it.folder("vm", msg("交換檔與睡眠映像", "Swap files and sleep image"), ["/private/var/vm"], keep, msg("重新開機後交換檔會變小", "swap files shrink after a restart"))
    it.folder("system-caches", msg("系統層快取", "System-wide caches"), ["/Library/Caches"], msg("通常不需要處理；重新開機後由各程式自己管理", "usually needs no action; each program manages its own"))
    it.folder("system-logs", msg("系統紀錄檔", "System logs"), ["/Library/Logs", "/private/var/log"], msg("由 macOS 自動輪替", "rotated by macOS"))
    it.folder("simulator-runtimes", msg("模擬器執行環境", "Simulator runtimes"), ["/Library/Developer/CoreSimulator"], msg("Xcode > Settings > Components 刪除不需要的平台版本", "delete unneeded platform versions in Xcode > Settings > Components"))
    it.folder("ios-backups", msg("iPhone／iPad 備份", "iPhone/iPad backups"), [os.path.join(ctx.home, "Library/Application Support/MobileSync/Backup")],
              msg("在 Finder 選擇裝置 > 管理備份，由使用者自己刪除", "in Finder, select the device > Manage Backups; the user deletes them"), msg("刪除後無法還原那些備份", "deleted backups cannot be recovered"))
    it.folder("cores", msg("程式當機記錄（core dump）", "Core dumps"), ["/cores"], msg("確認不需要後由使用者自己刪除", "let the user delete them once not needed"))


def scan_system(args, session: str) -> int:
    ctx = Ctx(session)
    it = Items(ctx)
    (_linux if IS_LINUX else _mac)(ctx, it)
    rows = [r for r in it.rows if r["Bytes"] or r["Bytes"] is None]
    info_only = {"swap", "vm", "flatpak"}
    known = sum(r["Bytes"] or 0 for r in rows if r["Id"] not in info_only)
    save_json(session, "system-items.json", {"collectedAt": now_iso(), "isAdmin": is_root(), "items": rows, "knownBytes": known,
                                             "needsAdmin": [r["Id"] for r in rows if r["Status"] == "needs-admin"]})
    out(msg("系統層項目（只列出；需要系統權限的指令請使用者自己執行，本工具不會執行 sudo）", "System items (listed only; commands that need root must be run by the user, this tool never runs sudo)"))
    label = {"ok": "", "partial": msg("（下限，部分讀不到）", " (lower bound, partly unreadable)"), "needs-admin": msg("（沒有權限讀取）", " (no permission to read)")}
    for r in sorted(rows, key=lambda r: -(r["Bytes"] or 0)):
        out(f"{fmt_size(r['Bytes']) if r['Bytes'] is not None else '?':>10}  {pad(r['Name'], 28)} {r['Path']}{label[r['Status']]}")
        out("            " + msg("官方做法：", "Official method: ") + r["Method"])
        for x in filter(None, (r["Note"], r["AdminSteps"] and msg("查看實際大小：", "See the real size: ") + r["AdminSteps"], ", ".join(map(str, next(iter(r["Extra"].values()), []) if r["Extra"] else [])))):
            out("            " + x)
    if not rows:
        out(msg("沒有找到。", "Nothing found."))
    return 0
