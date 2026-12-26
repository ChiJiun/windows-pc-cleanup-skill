"""系統層的記憶體數字。Linux 讀 /proc/meminfo；macOS 用 vm_stat、sysctl、memory_pressure（不帶參數，只顯示統計，不施加壓力）。"""
from __future__ import annotations

import re

from .common import IS_LINUX


def parse_meminfo(text: str) -> dict[str, int]:
    return {m.group(1): int(m.group(2)) * 1024 for m in re.finditer(r"^([^:\n]+):\s+(\d+) kB$", text, re.M)}


def parse_vm_stat(text: str) -> dict[str, int]:
    """回傳各類分頁的位元組數，鍵是小寫名稱（例如 pages free）。"""
    m = re.search(r"page size of (\d+) bytes", text)
    size = int(m.group(1)) if m else 4096
    return {k.strip().strip('"').lower(): int(v) * size for k, v in re.findall(r"^([^:\n]+):\s+(\d+)\.\s*$", text, re.M)}


def parse_swapusage(text: str) -> tuple[int, int]:
    """vm.swapusage: total = 2048.00M  used = 1024.00M  free = ...；回傳（總量, 已用）位元組。"""
    unit = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}
    vals = {k: int(float(v) * unit[u]) for k, v, u in re.findall(r"(total|used|free) = ([\d.]+)([KMG])", text)}
    return vals.get("total", 0), vals.get("used", 0)


def read_memory(runner) -> dict:
    res = {"ramTotalBytes": 0, "ramAvailableBytes": 0, "swapTotalBytes": 0, "swapUsedBytes": 0, "cacheBytes": 0, "compressedBytes": 0,
           "wiredBytes": 0, "slabBytes": 0, "commitUsedBytes": None, "commitLimitBytes": None, "freePercent": None, "pressureSome60": None}
    if IS_LINUX:
        with open("/proc/meminfo", encoding="ascii", errors="replace") as f:
            m = parse_meminfo(f.read())
        res.update(ramTotalBytes=m.get("MemTotal", 0), ramAvailableBytes=m.get("MemAvailable", m.get("MemFree", 0)),
                   swapTotalBytes=m.get("SwapTotal", 0), swapUsedBytes=m.get("SwapTotal", 0) - m.get("SwapFree", 0),
                   cacheBytes=m.get("Cached", 0) + m.get("Buffers", 0), compressedBytes=m.get("Zswap", 0), slabBytes=m.get("Slab", 0),
                   commitUsedBytes=m.get("Committed_AS"), commitLimitBytes=m.get("CommitLimit"))
        try:
            with open("/proc/pressure/memory", encoding="ascii") as f:
                p = re.search(r"^some .*avg60=([\d.]+)", f.read(), re.M)
            res["pressureSome60"] = float(p.group(1)) if p else None
        except OSError:
            pass
        return res
    total = runner.run(["/usr/sbin/sysctl", "-n", "hw.memsize"], timeout=10)
    vm = parse_vm_stat(runner.run(["/usr/bin/vm_stat"], timeout=10).out)
    swap = runner.run(["/usr/sbin/sysctl", "-n", "vm.swapusage"], timeout=10)
    st, su = parse_swapusage(swap.out)
    pressure = re.search(r"free percentage:\s*(\d+)%", runner.run(["/usr/bin/memory_pressure"], timeout=10).out)
    res.update(ramTotalBytes=int(total.out.strip() or 0) if total.ok else 0,
               # 可用：未使用、投機性預讀、可清除，以及不活躍的檔案快取（近似值；macOS 沒有等同 MemAvailable 的官方數字）
               ramAvailableBytes=vm.get("pages free", 0) + vm.get("pages speculative", 0) + vm.get("pages purgeable", 0) + vm.get("file-backed pages", 0),
               swapTotalBytes=st, swapUsedBytes=su, cacheBytes=vm.get("file-backed pages", 0),
               compressedBytes=vm.get("pages occupied by compressor", 0), wiredBytes=vm.get("pages wired down", 0),
               freePercent=int(pressure.group(1)) if pressure else None)
    res["ramAvailableBytes"] = min(res["ramAvailableBytes"], res["ramTotalBytes"])
    return res
