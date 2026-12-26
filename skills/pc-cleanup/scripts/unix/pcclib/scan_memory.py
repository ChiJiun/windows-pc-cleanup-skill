"""scan-memory：記憶體用量依程式彙總，找出佔用最多、殘留與持續成長的程式。唯讀，不結束任何程序。"""
from __future__ import annotations

import os
import time

from .common import IS_LINUX, fmt_size, now_iso, out, pad, save_json
from .ctx import Ctx
from .i18n import get_lang, msg
from .mask import protect_command
from .meminfo import read_memory
from .procs import Proc, assign_roots, is_stop, list_procs

GB = 1 << 30
AGENTS = {"claude", "codex", "gemini", "aider", "opencode", "cursor-agent", "goose"}
DEV_TOOLS = {"node", "deno", "bun", "python", "python3", "ruby", "java", "cargo", "rustc", "rust-analyzer", "esbuild", "tsserver", "vite", "webpack",
             "next-server", "npm", "pnpm", "yarn", "npx", "uv", "uvicorn", "gunicorn", "flask", "gopls", "clangd", "gradle", "headless_shell", "chrome-headless-shell"}


def _is_dev(p: Proc) -> bool:
    n = p.name.lower()
    return n in DEV_TOOLS or n.startswith(("python3.", "node ", "npm "))


def group_apps(procs: list[Proc]) -> list[dict]:
    assign_roots(procs)
    apps: dict = {}
    for p in procs:
        label = p.root.app if p.root else p.app
        a = apps.setdefault(label, {"Label": label, "Processes": 0, "PrivateBytes": 0, "WorkingSetBytes": 0, "System": p.uid != os.getuid(), "Agent": label.lower() in AGENTS, "DevServer": False, "_b": {}})
        a["Processes"] += 1
        a["PrivateBytes"] += p.private
        a["WorkingSetBytes"] += p.rss
        a["System"] = a["System"] and p.uid != os.getuid()
        a["DevServer"] = a["DevServer"] or _is_dev(p)
        b = a["_b"].setdefault(p.name, {"Name": p.name, "Count": 0, "PrivateBytes": 0})
        b["Count"] += 1
        b["PrivateBytes"] += p.private
    for a in apps.values():
        a["Breakdown"] = sorted(a.pop("_b").values(), key=lambda b: -b["PrivateBytes"])[:8]
    return sorted((a for a in apps.values() if a["PrivateBytes"]), key=lambda a: -a["PrivateBytes"])


def find_orphans(procs: list[Proc], now: float) -> list[dict]:
    """啟動它的程式已經結束、但自己還在執行的開發工具程序（父程序是 init、launchd 或使用者的 systemd）。"""
    by_pid = {p.pid: p for p in procs}
    kids: dict = {}
    for p in procs:
        kids.setdefault(p.ppid, []).append(p)
    res = []
    for p in procs:
        parent = by_pid.get(p.ppid)
        if p.uid != os.getuid() or not _is_dev(p) or now - p.start < 600 or not (p.ppid <= 1 or (parent and is_stop(parent.name) and parent.name not in ("cron", "crond"))):
            continue
        total, todo, seen = 0, [p], set()
        while todo:
            q = todo.pop()
            if q.pid not in seen:
                seen.add(q.pid)
                total += q.private
                todo += kids.get(q.pid, [])
        res.append({"Name": p.name, "Pid": p.pid, "Start": time.strftime("%Y-%m-%d %H:%M", time.localtime(p.start)), "LikelyTool": p.app, "SubtreePrivateBytes": total, "Command": protect_command(p.cmd)})
    return sorted(res, key=lambda o: -o["SubtreePrivateBytes"])


def find_growing(before: list[Proc], after: list[Proc], seconds: float) -> list[dict]:
    old = {(p.pid, round(p.start)): p for p in before}
    res = []
    for p in after:
        q = old.get((p.pid, round(p.start)))
        if q and seconds > 0:
            rate = (p.private - q.private) / (1 << 20) / (seconds / 60)
            if rate >= 20 and p.private - q.private >= 5 << 20:
                res.append({"Name": p.name, "App": p.root.app if p.root else p.app, "Pid": p.pid, "PrivateBytes": p.private, "PrivateMBPerMin": round(rate, 1)})
    return sorted(res, key=lambda g: -g["PrivateMBPerMin"])


def make_findings(sys_: dict, apps: list[dict], orphans: list[dict], growing: list[dict]) -> list[dict]:
    res = []

    def add(sev, id_, title, who, size, why, advice, caution="", reclaim=0):
        res.append({"Severity": sev, "Id": id_, "Title": title, "Who": who, "Bytes": size, "Why": why, "Advice": advice, "UserAction": True, "Caution": caution, "EstimatedReclaimBytes": reclaim})

    save = msg("關閉前先存檔", "save your work first")
    total, avail = sys_["ramTotalBytes"], sys_["ramAvailableBytes"]
    top = [a for a in apps if not a["System"]][:3]
    who = ", ".join(f"{a['Label']} {fmt_size(a['PrivateBytes'])}" for a in top)
    if total and avail < total * 0.10:
        add("critical" if avail < total * 0.05 else "warn", "ram-low", msg("可用記憶體偏低", "Available memory is low"), who, avail,
            msg(f"可用 {fmt_size(avail)}，占全部的 {avail / total:.0%}", f"{fmt_size(avail)} available, {avail / total:.0%} of the total"), msg("關閉暫時不用、用量最大的程式", "close the largest apps you are not using"), save)
    if sys_["swapTotalBytes"] and sys_["swapUsedBytes"] > max(GB, sys_["swapTotalBytes"] * 0.5):
        add("warn", "swap-high", msg("交換空間用量高", "Heavy swap use"), who, sys_["swapUsedBytes"], msg("記憶體不夠時會改用磁碟，速度變慢", "the disk is used in place of memory, which is slow"),
            msg("關閉用量最大的程式；已經換出去的部分要重新開啟程式或重新開機才會消失", "close the largest apps; swapped pages go away only after restarting the app or the computer"), save)
    if (sys_.get("pressureSome60") or 0) > 10:
        add("warn", "pressure", msg("程式正在等待記憶體", "Programs are waiting for memory"), who, 0, msg(f"過去 60 秒有 {sys_['pressureSome60']}% 的時間在等記憶體", f"{sys_['pressureSome60']}% of the last 60 seconds was spent waiting for memory"),
            msg("關閉用量最大的程式", "close the largest apps"), save)
    for a in top:
        if total and a["PrivateBytes"] > max(2 * GB, total * 0.25):
            add("warn", "top-app", msg(f"{a['Label']} 占用大量記憶體", f"{a['Label']} uses a lot of memory"), a["Label"], a["PrivateBytes"], msg(f"共 {a['Processes']} 個程序", f"{a['Processes']} processes"),
                msg("不用時關閉，或重新啟動這個程式", "close it when not in use, or restart it"), save, a["PrivateBytes"])
    big = [o for o in orphans if o["SubtreePrivateBytes"] >= 100 << 20]
    if big:
        size = sum(o["SubtreePrivateBytes"] for o in big)
        add("warn", "orphans", msg(f"有 {len(big)} 個開發工具可能是殘留的", f"{len(big)} dev tool processes may be left over"), ", ".join(f"{o['Name']} ({o['Pid']})" for o in big[:5]), size,
            msg("啟動它們的程式已經結束", "the program that started them has ended"), msg("由使用者確認沒有在用後自己結束", "the user should end them after checking they are not needed"),
            msg("可能是刻意放在背景執行的服務", "they may be services left running on purpose"), size)
    for g in growing[:3]:
        add("info", "growing", msg(f"{g['App']} 的記憶體在增加", f"Memory of {g['App']} is growing"), f"{g['Name']} (PID {g['Pid']})", g["PrivateBytes"], msg(f"取樣期間每分鐘增加約 {g['PrivateMBPerMin']} MB", f"about {g['PrivateMBPerMin']} MB per minute while sampled"),
            msg("時間很短，不一定是洩漏；過一段時間再掃一次比較", "the sample is short, so it may not be a leak; scan again later and compare"))
    return res


def analyze(ctx: Ctx, sample: int) -> dict:
    t0 = time.monotonic()
    first = list_procs(ctx.runner)
    if sample:
        time.sleep(sample)
        procs = list_procs(ctx.runner)
    else:
        procs = first
    apps = group_apps(procs)
    growing = find_growing(first, procs, sample) if sample else []
    sys_ = read_memory(ctx.runner)
    sys_["ramUsedPercent"] = round(100 * (1 - sys_["ramAvailableBytes"] / sys_["ramTotalBytes"]), 1) if sys_["ramTotalBytes"] else None
    lim = sys_["commitLimitBytes"]
    sys_["commitPercent"] = round(100 * sys_["commitUsedBytes"] / lim, 1) if lim else None
    orphans = find_orphans(procs, time.time())
    return {"collectedAt": now_iso(), "lang": get_lang(), "seconds": round(time.monotonic() - t0, 1), "sampleSeconds": sample, "system": sys_, "apps": apps[:40],
            "orphanCount": len(orphans), "orphans": orphans[:20], "growing": growing[:20], "findings": make_findings(sys_, apps, orphans, growing),
            "privateBytesMeaning": "RssAnon + VmSwap" if IS_LINUX else "RSS"}


def scan_memory(args, session: str) -> int:
    m = analyze(Ctx(session), args.sample_seconds)
    save_json(session, "memory.json", m)
    s = m["system"]
    out(msg(f"記憶體：總共 {fmt_size(s['ramTotalBytes'])}，可用 {fmt_size(s['ramAvailableBytes'])}（已用 {s['ramUsedPercent']}%），交換空間已用 {fmt_size(s['swapUsedBytes'])}",
            f"Memory: total {fmt_size(s['ramTotalBytes'])}, available {fmt_size(s['ramAvailableBytes'])} ({s['ramUsedPercent']}% used), swap used {fmt_size(s['swapUsedBytes'])}"))
    if not IS_LINUX:
        out(msg("macOS 的數字是常駐記憶體（RSS），共用的部分會重複計算，和「活動監視器」的記憶體欄不同。", "macOS figures are resident size (RSS); shared memory is counted more than once, so they differ from Activity Monitor."))
    out(msg("依程式彙總（子程序算在啟動它的程式）:", "By app (child processes count toward the app that started them):"))
    for a in m["apps"][:args.top]:
        out(f"  {fmt_size(a['PrivateBytes']):>10}  {pad(a['Label'], 28)} x{a['Processes']}")
    for o in m["orphans"][:10]:
        out(msg("可能殘留：", "Possibly left over: ") + f"{o['Name']} PID {o['Pid']} {fmt_size(o['SubtreePrivateBytes'])} {msg('啟動於', 'started')} {o['Start']}  {o['Command']}")
    for f in m["findings"]:
        out(f"[{f['Severity']}] {f['Title']}: {f['Who']}. {f['Why']}. {f['Advice']}" + (f" ({f['Caution']})" if f["Caution"] else ""))
    out(msg("只分析，沒有結束任何程序。命令列裡的機密已依樣式遮蔽，分享前請再檢查一次。", "Analysis only; no process was ended. Secrets in command lines are masked by pattern; check again before sharing."))
    return 0
