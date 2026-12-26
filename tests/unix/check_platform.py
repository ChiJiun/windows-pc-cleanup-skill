"""CI 用：在真的系統上執行一次外部指令，確認輸出格式和解析方式相符。唯讀。

macOS 沒有實機可以測試，所以這裡把「解析不到」當成失敗，避免解析壞掉時掃描只是默默顯示空白。
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile

from helper import IS_MAC

from pcclib import fsutil, health, meminfo, procs, runcmd, scan_overview
from pcclib.ctx import Ctx

ctx = Ctx()
runner = ctx.runner
failed = []


def check(name: str, ok, detail: str = "") -> None:
    print(("OK   " if ok else "FAIL ") + name, detail)
    if not ok:
        failed.append(name)


mounts = fsutil.MountTable.load()
check("root mount", mounts.find("/").local, mounts.find("/").fstype)
ps = procs.list_procs(runner)
check("process list", len(ps) > 5 and any(p.rss for p in ps) and any(p.cpu for p in ps), str(len(ps)))
check("process start times", all(p.start > 1e9 for p in ps if p.pid > 1))
check("boot time", scan_overview.boot_time(ctx) > 1e9)
m = meminfo.read_memory(runner)
check("memory", 0 < m["ramAvailableBytes"] < m["ramTotalBytes"], str({k: v for k, v in m.items() if v}))
# 自己啟動一個工作目錄已知的程序，確認看得到它（自己和上層程序不算在內，所以不能只看有沒有資料）
with tempfile.TemporaryDirectory() as d:
    d = os.path.realpath(d)
    child = subprocess.Popen([sys.executable, "-c", "print(1, flush=True); import time; time.sleep(60)"], cwd=d, stdout=subprocess.PIPE)
    child.stdout.readline()
    found = [(p.pid, why) for p, why in Ctx().usage.users_of(d)]
    child.kill()
    child.communicate()
    check("working folder of another process", (child.pid, "cwd") in found, str(found))
cpu = health.cpu_sample(ctx, 1)
check("cpu", cpu["totalPercent"] is not None and 0 <= cpu["totalPercent"] <= 100, str(cpu["totalPercent"]))
check("disk health", health.disk_health(ctx) or not IS_MAC, str(health.disk_health(ctx)))
if IS_MAC:
    check("vm_stat fields", m["wiredBytes"] and m["cacheBytes"])
    check("memory_pressure", m["freePercent"] is not None, str(m["freePercent"]))
    check("data volume", mounts.is_point("/System/Volumes/Data"))
    check("dataless download can be turned off", fsutil.disable_dataless_download())
    r = runner.run(["/usr/bin/tmutil", "listlocalsnapshots", "/"], timeout=30)
    check("tmutil", r.ok, r.out.strip()[:200])
    r = runner.run(["/bin/launchctl", "print-disabled", "system"], timeout=15)
    check("launchctl print-disabled", r.ok, r.out.strip()[:200])
    check("ps matches the process name", isinstance(runcmd.Runner(mounts).find("ps"), str))
sys.exit(1 if failed else 0)
