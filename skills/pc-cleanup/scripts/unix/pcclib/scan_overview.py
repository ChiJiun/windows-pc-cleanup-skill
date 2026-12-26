"""scan-overview、measure-free：系統概況與磁碟可用空間。唯讀。"""
from __future__ import annotations

import os
import platform
import re
import time

from .common import IS_LINUX, IS_MAC, fmt_size, is_root, now_iso, out, pad, save_json
from .ctx import Ctx
from .fsutil import MountTable, disks
from .i18n import msg
from .meminfo import read_memory


def _file(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip().strip("\0")
    except OSError:
        return ""


def os_name() -> str:
    if IS_MAC:
        return f"macOS {platform.mac_ver()[0]} ({platform.machine()})"
    m = re.search(r'^PRETTY_NAME="?([^"\n]*)', _file("/etc/os-release"), re.M)
    return f"{m.group(1) if m else 'Linux'} ({platform.release()}, {platform.machine()})"


def is_wsl() -> bool:
    return IS_LINUX and "microsoft" in platform.release().lower()


def sysctl(ctx: Ctx, name: str) -> str:
    r = ctx.runner.run(["/usr/sbin/sysctl", "-n", name], timeout=10)
    return r.out.strip() if r.ok else ""


def boot_time(ctx: Ctx) -> float:
    if IS_LINUX:
        m = re.search(r"^btime (\d+)", _file("/proc/stat"), re.M)
        return float(m.group(1)) if m else 0.0
    m = re.search(r"sec = (\d+)", sysctl(ctx, "kern.boottime"))
    return float(m.group(1)) if m else 0.0


def scan_overview(args, session: str) -> int:
    ctx = Ctx(session)
    mem = read_memory(ctx.runner)
    groups: dict[str, list] = {}
    for p in ctx.procs:
        g = groups.setdefault(p.app, [p.app, 0, 0])
        g[1] += 1
        g[2] += p.rss
    top = sorted(groups.values(), key=lambda g: -g[2])[: args.top]
    if IS_MAC:
        model, cpu, bios = sysctl(ctx, "hw.model"), sysctl(ctx, "machdep.cpu.brand_string"), ""
    else:
        vendor, product = _file("/sys/class/dmi/id/sys_vendor"), _file("/sys/class/dmi/id/product_name")
        model = f"{vendor} {product}".strip() or _file("/proc/device-tree/model")
        m = re.search(r"^(?:model name|Model)\s*:\s*(.+)$", _file("/proc/cpuinfo"), re.M)
        cpu, bios = m.group(1) if m else platform.machine(), _file("/sys/class/dmi/id/bios_version")
    boot = boot_time(ctx)
    ov = {
        "collectedAt": now_iso(), "platform": "macos" if IS_MAC else "linux", "os": os_name(), "model": model, "bios": bios, "cpu": cpu,
        "logicalCpus": os.cpu_count(), "lastBoot": time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(boot)) if boot else "",
        "ramTotalBytes": mem["ramTotalBytes"], "ramFreeBytes": mem["ramAvailableBytes"],
        "swapTotalBytes": mem["swapTotalBytes"], "swapUsedBytes": mem["swapUsedBytes"],
        "drives": disks(ctx.mounts), "topMemory": [{"Name": n, "Count": c, "WorkingSetBytes": b} for n, c, b in top],
        "isAdmin": is_root(), "isWsl": is_wsl(),
    }
    save_json(session, "overview.json", ov)
    out(msg("系統", "System") + f": {ov['os']} | {model or '-'} | {cpu}")
    out(msg(f"記憶體: 總共 {fmt_size(mem['ramTotalBytes'])}，可用 {fmt_size(mem['ramAvailableBytes'])}，交換空間已用 {fmt_size(mem['swapUsedBytes'])} / {fmt_size(mem['swapTotalBytes'])}",
            f"Memory: total {fmt_size(mem['ramTotalBytes'])}, available {fmt_size(mem['ramAvailableBytes'])}, swap used {fmt_size(mem['swapUsedBytes'])} / {fmt_size(mem['swapTotalBytes'])}"))
    for d in ov["drives"]:
        out(msg(f"磁碟 {d['Drive']} 可用 {fmt_size(d['FreeBytes'])} / {fmt_size(d['SizeBytes'])}（{d['FileSystem']}）",
                f"Disk {d['Drive']} free {fmt_size(d['FreeBytes'])} / {fmt_size(d['SizeBytes'])} ({d['FileSystem']})"))
    if ov["isWsl"]:
        out(msg("這是 WSL：這裡的磁碟空間在 Windows 的虛擬硬碟裡，清掉後 Windows 的可用空間不會馬上變多。",
                "This is WSL: this disk lives inside a Windows virtual disk, so space freed here does not immediately show up in Windows."))
    out(msg(f"記憶體占用前 {args.top} 名（常駐記憶體，共用的部分會重複計算）:", f"Top {args.top} processes by memory (resident; shared memory is counted more than once):"))
    for t in ov["topMemory"]:
        out(f"  {pad(t['Name'], 28)} x{t['Count']:<4} {fmt_size(t['WorkingSetBytes'])}")
    return 0


def measure_free(args, session: str | None) -> int:
    """每個磁碟一行：掛載點、可用位元組、可讀大小（以 Tab 分隔，不隨語言變化）。"""
    for d in disks(MountTable.load()):
        out_line = "\t".join((d["Drive"], str(d["FreeBytes"]), fmt_size(d["FreeBytes"])))
        print(out_line.encode("utf-8", "backslashreplace").decode("utf-8"))
    return 0
