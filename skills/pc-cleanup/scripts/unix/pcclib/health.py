"""health-check：開機時間、CPU、記憶體、電池、磁碟與系統服務狀態。唯讀。"""
from __future__ import annotations

import glob
import os
import plistlib
import re
import time

from .common import IS_LINUX, now_iso, out, read_json, save_json, fmt_size
from .ctx import Ctx
from .fsutil import disks
from .i18n import msg
from .procs import list_procs
from .scan_memory import analyze
from .scan_overview import _file, boot_time


def _cpu_times() -> tuple[int, int, int]:
    """/proc/stat 第一行：回傳（全部, 閒置, 核心）的累計時間。"""
    v = [int(x) for x in _file("/proc/stat").split("\n")[0].split()[1:9]]
    return sum(v), v[3] + v[4], v[2] + v[5] + v[6]


def parse_top_cpu(text: str) -> tuple[float, float] | None:
    """macOS 的 top -l：取最後一次取樣，回傳（使用者 %, 核心 %）。"""
    m = re.findall(r"CPU usage: ([\d.]+)% user, ([\d.]+)% sys", text)
    return (float(m[-1][0]), float(m[-1][1])) if m else None


def cpu_sample(ctx: Ctx, seconds: int) -> dict:
    before = {(p.pid, round(p.start)): p for p in list_procs(ctx.runner)}
    t0 = time.monotonic()
    if IS_LINUX:
        a = _cpu_times()
        time.sleep(seconds)
        b = _cpu_times()
        total = max(1, b[0] - a[0])
        busy, kernel = 100 * (1 - (b[1] - a[1]) / total), 100 * (b[2] - a[2]) / total
        res = {"totalPercent": round(busy, 1), "privilegedPercent": round(kernel, 1), "userPercent": round(max(0.0, busy - kernel), 1)}
    else:
        got = parse_top_cpu(ctx.runner.run(["/usr/bin/top", "-l", "2", "-n", "0", "-s", str(max(1, seconds))], timeout=seconds + 30).out)
        res = {"totalPercent": round(sum(got), 1), "privilegedPercent": got[1], "userPercent": got[0]} if got else {"totalPercent": None, "privilegedPercent": None, "userPercent": None}
    took = max(0.1, time.monotonic() - t0)
    groups: dict = {}
    for p in list_procs(ctx.runner):
        q = before.get((p.pid, round(p.start)))
        if q and p.pid != os.getpid():
            g = groups.setdefault(p.app, {"Name": p.app, "Instances": 0, "CpuPercent": 0.0})
            g["Instances"] += 1
            g["CpuPercent"] += 100 * max(0.0, p.cpu - q.cpu) / took / (os.cpu_count() or 1)
    top = sorted(groups.values(), key=lambda g: -g["CpuPercent"])[:10]
    for g in top:
        g["CpuPercent"] = round(g["CpuPercent"], 1)
    return {**res, "topProcesses": [g for g in top if g["CpuPercent"] > 0]}


def battery(ctx: Ctx, base: str = "/sys/class/power_supply") -> dict | None:
    if IS_LINUX:
        for d in sorted(glob.glob(f"{base}/BAT*")):
            for kind in ("energy", "charge"):
                full, design = _file(f"{d}/{kind}_full"), _file(f"{d}/{kind}_full_design")
                if full.isdigit() and design.isdigit() and int(design):
                    cyc = _file(f"{d}/cycle_count")
                    mwh = kind == "energy"  # energy_* 是 µWh；charge_* 是 µAh，只能算比例
                    return {"designMWh": int(design) // 1000 if mwh else None, "fullChargeMWh": int(full) // 1000 if mwh else None,
                            "healthPercent": round(100 * int(full) / int(design), 1), "cycleCount": int(cyc) if cyc.isdigit() and int(cyc) else None}
        return None
    r = ctx.runner.run(["/usr/sbin/system_profiler", "SPPowerDataType", "-json"], timeout=30)
    # JSON 的鍵名沒有找到官方文件，所以在整份輸出裡找看起來相符的值，找不到就不顯示
    pct = re.search(r'"sppower_battery_health_maximum_capacity"\s*:\s*"(\d+)%"', r.out)
    cyc = re.search(r'"sppower_battery_cycle_count"\s*:\s*"?(\d+)', r.out)
    if not pct and not cyc:
        return None
    return {"designMWh": None, "fullChargeMWh": None, "healthPercent": int(pct.group(1)) if pct else None, "cycleCount": int(cyc.group(1)) if cyc else None}


def disk_health(ctx: Ctx) -> list[dict]:
    if IS_LINUX:
        res = []
        for d in sorted(glob.glob("/sys/block/*")):
            name = os.path.basename(d)
            if name.startswith(("loop", "ram", "zram", "dm-", "md", "sr", "fd")):
                continue
            model = _file(f"{d}/device/model") or name
            state = _file(f"{d}/device/state")
            res.append({"Name": f"{model} ({name})", "Health": "Unknown", "Status": state or "-"})
        return res
    r = ctx.runner.run(["/usr/sbin/diskutil", "info", "-plist", "disk0"], timeout=30)
    try:
        p = plistlib.loads(os.fsencode(r.out))
        return [{"Name": str(p.get("MediaName") or "disk0"), "Health": str(p.get("SMARTStatus") or "Unknown"), "Status": "SMART"}]
    except Exception:  # 輸出不是 plist（例如指令失敗）
        return []


def health_check(args, session: str) -> int:
    ctx = Ctx(session)
    findings: list[dict] = []

    def add(sev: str, area: str, title: str, detail: str = "", advice: str = "") -> None:
        findings.append({"Severity": sev, "Area": area, "Title": title, "Detail": detail, "Advice": advice})

    boot = boot_time(ctx)
    hours = round((time.time() - boot) / 3600, 1) if boot else None
    if hours and hours > 24 * 30:
        add("info", msg("系統", "System"), msg(f"已經 {hours / 24:.0f} 天沒有重新開機", f"Not restarted for {hours / 24:.0f} days"), "", msg("有空時重新開機，套用更新並釋放交換空間", "restart when convenient to apply updates and release swap"))
    cpu = cpu_sample(ctx, args.sample_seconds)
    if (cpu["totalPercent"] or 0) > 85:
        add("warn", "CPU", msg("CPU 使用率很高", "High CPU use"), ", ".join(f"{p['Name']} {p['CpuPercent']}%" for p in cpu["topProcesses"][:3]), msg("確認這些程式是不是正在工作", "check whether these programs are doing useful work"))
    drives = disks(ctx.mounts)
    for d in drives:
        free = d["FreeBytes"] / d["SizeBytes"]
        if free < 0.10 and d["FreeBytes"] < 50 << 30:
            add("critical" if free < 0.05 else "warn", msg("磁碟", "Disk"), msg(f"{d['Drive']} 可用空間不足", f"{d['Drive']} is running out of space"), f"{fmt_size(d['FreeBytes'])} / {fmt_size(d['SizeBytes'])} ({free:.0%})", msg("用掃描結果挑選可以清理的項目", "pick items to clean from the scan results"))
        if d["InodesTotal"] and d["InodesFree"] < d["InodesTotal"] * 0.05:
            add("warn", msg("磁碟", "Disk"), msg(f"{d['Drive']} 的 inode 快用完了（檔案數量太多）", f"{d['Drive']} is running out of inodes (too many files)"), f"{d['InodesFree']:,} / {d['InodesTotal']:,}", msg("清理有大量小檔案的資料夾，例如 node_modules 或快取", "clean folders with many small files, such as node_modules or caches"))
        if IS_LINUX and d["Drive"] == "/" and "ro" in ctx.mounts.find("/").options.split(","):
            add("info", msg("磁碟", "Disk"), msg("根目錄是唯讀掛載", "The root file system is mounted read-only"), "", msg("不可變的發行版是正常的；其他情況可能是檔案系統發生錯誤，請看 journalctl -k", "normal on immutable distributions; otherwise the file system may have errors, see journalctl -k"))
    phys = disk_health(ctx)
    for p in phys:
        if p["Health"] not in ("Unknown", "Verified", "Not Supported"):
            add("critical", msg("磁碟", "Disk"), msg(f"{p['Name']} 的 SMART 狀態：{p['Health']}", f"SMART status of {p['Name']}: {p['Health']}"), "", msg("立刻備份重要資料", "back up important data now"))
    settings = []
    if IS_LINUX:
        if phys:
            settings.append({"Name": msg("磁碟 SMART 健康狀態", "Disk SMART health"), "Value": "-", "Status": "unknown", "Advice": msg("需要系統權限；使用者可以自己執行 sudo smartctl -H /dev/<磁碟>（smartmontools 套件）", "needs root; the user can run sudo smartctl -H /dev/<disk> (smartmontools package)")})
        m = re.search(r"^oom_kill (\d+)$", _file("/proc/vmstat"), re.M)
        if m and int(m.group(1)):
            add("warn", msg("記憶體", "Memory"), msg(f"開機以來有 {m.group(1)} 個程序因為記憶體不足被系統結束", f"{m.group(1)} processes were killed for lack of memory since startup"), "", msg("用 journalctl -k 看是哪些程式", "see which ones with journalctl -k"))
        r = ctx.runner.run(["systemctl", "--failed", "--no-legend", "--plain", "--no-pager"], timeout=15)
        units = [x.split()[0] for x in r.out.strip().split("\n") if x.split()] if r.ok else []
        if units:
            add("warn", msg("系統服務", "Services"), msg(f"有 {len(units)} 個系統服務啟動失敗", f"{len(units)} system services failed"), ", ".join(units[:10]), msg("用 systemctl status <名稱> 看原因", "run systemctl status <name> for the reason"))
        if os.path.exists("/run/reboot-required") or os.path.exists("/var/run/reboot-required"):
            add("info", msg("系統", "System"), msg("已安裝的更新要重新開機才會生效", "Installed updates need a restart"), "", msg("有空時重新開機", "restart when convenient"))
        zombies = sum(1 for p in ctx.procs if p.threads and not p.rss and p.uid == os.getuid() and not p.cmd)
        if zombies > 20:
            add("info", msg("系統", "System"), msg(f"有 {zombies} 個已結束但沒有被回收的程序", f"{zombies} ended processes were not cleaned up"), "", msg("重新啟動產生它們的程式", "restart the program that created them"))
        gov = _file("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor")
        if gov:
            settings.append({"Name": msg("CPU 調速模式", "CPU governor"), "Value": gov, "Status": "notice" if gov == "powersave" and not _file("/sys/devices/system/cpu/intel_pstate/status") else "ok", "Advice": ""})
    bat = battery(ctx)
    if bat and bat["healthPercent"] is not None and bat["healthPercent"] < 80:
        add("warn" if bat["healthPercent"] >= 60 else "critical", msg("電池", "Battery"), msg(f"電池健康度 {bat['healthPercent']}%", f"Battery health {bat['healthPercent']}%"), "", msg("續航會變短；需要時更換電池", "battery life is reduced; replace it if needed"))
    mem = read_json(session, "memory.json")  # 剛才做過記憶體分析就直接用
    if not (isinstance(mem, dict) and isinstance(mem.get("findings"), list) and isinstance(mem.get("system"), dict)):
        mem = analyze(ctx, 0)
    for f in mem["findings"]:
        if f["Severity"] != "info":
            add(f["Severity"], msg("記憶體", "Memory"), f["Title"], f"{f['Who']}. {f['Why']}", f["Advice"])
    order = {"critical": 0, "warn": 1, "info": 2}
    findings.sort(key=lambda f: order[f["Severity"]])
    s = mem["system"]
    save_json(session, "health.json", {
        "collectedAt": now_iso(), "uptimeHours": hours, "cpu": cpu, "memory": {"usedPercent": s["ramUsedPercent"], "commitPercent": s["commitPercent"], "swapUsedBytes": s["swapUsedBytes"], "swapTotalBytes": s["swapTotalBytes"]},
        "memoryAnalysisFindings": len(mem["findings"]), "battery": bat, "disks": phys, "drives": drives, "performanceSettings": settings, "findings": findings})
    out(msg(f"已開機 {hours} 小時；CPU {cpu['totalPercent']}%；記憶體已用 {s['ramUsedPercent']}%", f"Up {hours} hours; CPU {cpu['totalPercent']}%; memory {s['ramUsedPercent']}% used"))
    if bat:
        cycles = bat["cycleCount"] if bat["cycleCount"] is not None else "-"
        out(msg(f"電池健康度 {bat['healthPercent']}%，循環次數 {cycles}", f"Battery health {bat['healthPercent']}%, cycles {cycles}"))
    for p in phys:
        out(f"{msg('磁碟', 'Disk')} {p['Name']}: {p['Health']}")
    for f in findings:
        out(f"[{f['Severity']}] {f['Area']}: {f['Title']}" + (f" ({f['Detail']})" if f["Detail"] else "") + (f" -> {f['Advice']}" if f["Advice"] else ""))
    for x in settings:
        out(f"{x['Name']}: {x['Value']} {x['Advice']}")
    if not findings:
        out(msg("沒有發現異常。", "No problems found."))
    return 0
