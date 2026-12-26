"""scan-cleanup-targets：快取、暫存、垃圾桶與 Docker 的大小。唯讀。"""
from __future__ import annotations

import os
import stat
import time

from .cachelist import CLEAR, MANUAL, OLD_FILES, TRASH, Entry, app_entries, dev_tool_entries, leftovers
from .common import IS_MAC, PccError, env_path, fmt_size, is_root, iso, now_iso, out, pad, save_json
from .ctx import Ctx
from .docker import docker_usage
from .fsutil import WalkStats, is_under, list_dir, measure
from .guard import CLEAR as P_CLEAR, OLD as P_OLD, TRASH as P_TRASH
from .i18n import msg
from .procs import running


def allowed(ctx: Ctx, path: str, action: str) -> tuple[str, str, list]:
    """清理子命令會不會接受這個位置：（做法, 原因, 裡面的 git 專案）。不接受時做法是 manual（由使用者用 Method 的做法處理）。"""
    if action == MANUAL:
        return MANUAL, "", []
    try:
        t = ctx.guard.check(path, {OLD_FILES: P_OLD, TRASH: P_TRASH}.get(action, P_CLEAR), allow_git=True)
        return action, "", t.git_repos
    except PccError as e:
        return MANUAL, getattr(e, "why", str(e)), []


def _target(ctx: Ctx, e: Entry, cut: float) -> dict | None:
    real = ctx.real(e.path)
    if not real or not os.path.isdir(real):
        return None
    tally, st = measure(real, ctx.mounts, cut)
    action, why, repos = allowed(ctx, e.path, e.action)
    method, risk, reclaimable = e.method, e.risk, tally.reclaimable
    if why and any(x in method for x in (CLEAR, OLD_FILES, TRASH)):  # 不能叫使用者用會被拒絕的子命令
        method = msg("本工具不處理：", "not handled by this tool: ") + why
    if repos:
        risk = "B"
        method += msg(f"。裡面有 {len(repos)} 個 git 專案（例如 {repos[0]}），要使用者確認都不需要後，才能加上 --allow-git-repos",
                      f". It contains {len(repos)} git repositories (e.g. {repos[0]}); add --allow-git-repos only after the user confirms none are needed")
    odd = ctx.guard.misplaced(e.path) or ctx.guard.misplaced(real)
    if odd:  # 裡面可能混著使用者自己的檔案：不能標成可以放心清的快取，官方的清除指令也不能直接用
        action, risk, reclaimable, why, repos = MANUAL, "B", 0, odd, []
        method = msg(f"設定異常：這個快取的位置（環境變數或工具的設定）在{odd}。先請使用者改正設定，並分開裡面自己的檔案；改正前不要執行清除指令",
                     f"unusual setting: this cache location (environment variable or tool setting) is in {odd}. The user should fix the setting and separate their own files first; do not run the clear command before that")
    return {
        "Id": e.id, "Name": e.name, "Path": e.path, "RealPath": real, "Drive": ctx.drive_of(real), "IsLink": real != e.path,
        "Bytes": tally.bytes, "ReclaimableBytes": reclaimable, "Files": tally.files, "OldBytes": tally.old_bytes, "Risk": risk, "Method": method,
        "Action": action, "ActionReason": why, "GitRepos": repos, "Procs": e.procs, "RunningApps": running(ctx.procs, e.procs),
        "UnreadableItems": st.errors, "SkippedMounts": st.mounts, "CloudOnlyItems": st.dataless, "LastWrite": iso(tally.newest),
    }


def trash_info(ctx: Ctx) -> dict:
    from .trash import trash_dir
    base = trash_dir()
    real = ctx.real(base if IS_MAC else os.path.join(base, "files"))
    res = {"Path": base, "Count": 0, "Bytes": 0, "Status": "ok"}
    if not real:
        return res
    try:
        res["Count"] = len(os.listdir(real))
    except OSError:
        res["Status"] = "unreadable"  # macOS 沒有「完整磁碟取用權限」時會這樣
        return res
    tally, st = measure(real, ctx.mounts)
    res.update(Bytes=tally.bytes, Status="partial" if st.errors else "ok")
    return res


def temp_top(ctx: Ctx, limit: int) -> list[dict]:
    """暫存資料夾第一層裡，屬於目前使用者的最大項目。"""
    roots, res = [], []
    for r in ("/tmp", "/var/tmp", env_path("TMPDIR")):
        real = ctx.real(r) if r else None
        if real and real not in roots:
            roots.append(real)
    for r in roots:
        dirs, files = list_dir(r, ctx.mounts, WalkStats(), None) or ([], [])
        for n, st in dirs + files:
            if st.st_uid != os.geteuid():
                continue
            p = f"{r}/{n}"
            tally, _ = measure(p, ctx.mounts)
            if tally.bytes:
                res.append({"Name": n, "Path": p, "Bytes": tally.bytes, "LastWrite": iso(tally.newest), "IsFolder": stat.S_ISDIR(st.st_mode)})
    return sorted(res, key=lambda x: -x["Bytes"])[:limit]


def profile_links(ctx: Ctx) -> list[dict]:
    """家目錄第一層的符號連結：清連結的位置，釋放的是連結目標所在磁碟的空間。"""
    res = []
    try:
        with os.scandir(ctx.home) as it:
            for e in it:
                if e.is_symlink():
                    res.append({"Path": e.path, "Target": os.readlink(e.path), "LinkType": "SymbolicLink"})
    except OSError:
        pass
    return sorted(res, key=lambda x: x["Path"])


def scan_targets(args, session: str) -> int:
    ctx = Ctx(session)
    cut = time.time() - args.older_than_days * 86400
    entries = dev_tool_entries(ctx, args.tool_queries) + app_entries(ctx)
    rows, small = [], 0
    for e in entries:
        t = _target(ctx, e, cut)
        if t:
            rows.append(t)
    known = [r["RealPath"] for r in rows]
    for e in leftovers(ctx, [r["Path"] for r in rows]):
        t = _target(ctx, e, cut)
        if not t or any(is_under(k, t["RealPath"]) or is_under(t["RealPath"], k) for k in known):
            continue
        if t["Bytes"] < args.min_size_mb << 20:
            small += t["Bytes"]
            continue
        rows.append(t)
    rows = [r for r in rows if r["Bytes"] or r["UnreadableItems"]]
    rows.sort(key=lambda r: -r["Bytes"])
    status, docker = docker_usage(ctx)
    res = {
        "collectedAt": now_iso(), "olderThanDays": args.older_than_days, "targets": rows, "otherSmallCacheBytes": small,
        "userProfileLinks": profile_links(ctx), "tempTop": temp_top(ctx, args.top), "recycleBin": trash_info(ctx),
        "docker": docker, "dockerStatus": status, "toolQueriesSkipped": ctx.runner.skipped, "toolQueries": args.tool_queries, "isAdmin": is_root(),
    }
    save_json(session, "cleanup-targets.json", res)

    out(msg("清理目標（實際占用；只列出，沒有刪除任何東西）", "Cleanup targets (allocated size; listed only, nothing was deleted)"))
    out(f"{pad(msg('項目', 'Item'), 34)} {msg('風險', 'Risk'):>4} {msg('大小', 'Size'):>10} {msg('做法', 'Action')}")
    for r in rows:
        note = []
        if r["RunningApps"]:
            note.append(msg("執行中：", "running: ") + ", ".join(r["RunningApps"]))
        if r["IsLink"]:
            note.append(msg("實際位置 ", "real location ") + r["RealPath"])
        if r["UnreadableItems"]:
            note.append(msg(f"有 {r['UnreadableItems']} 個項目讀不到，大小是下限", f"{r['UnreadableItems']} unreadable items, size is a lower bound"))
        how = r["Action"] if r["Action"] in (CLEAR, OLD_FILES) and not r["GitRepos"] else r["Method"]
        out(f"{pad(r['Name'], 34)} {r['Risk']:>4} {fmt_size(r['Bytes']):>10}  {how}" + (f"  [{'; '.join(note)}]" if note else ""))
        out(f"      {r['Path']}")
    if small:
        out(msg(f"其他小於 {args.min_size_mb} MB 的快取合計 {fmt_size(small)}", f"Other caches under {args.min_size_mb} MB: {fmt_size(small)} in total"))
    rb = res["recycleBin"]
    out(msg("垃圾桶：", "Trash: ") + (msg("讀不到（macOS 需要「完整磁碟取用權限」）", "unreadable (macOS needs Full Disk Access)") if rb["Status"] == "unreadable"
                                    else msg(f"{rb['Count']} 個項目，{fmt_size(rb['Bytes'])}", f"{rb['Count']} items, {fmt_size(rb['Bytes'])}")))
    texts = {
        "ok": "", "not-installed": msg("沒有安裝", "not installed"), "not-run": msg("沒有在執行，沒有去啟動它", "not running; it was not started"),
        "remote": msg("設定連到其他電腦，沒有查詢", "configured for another computer; not queried"), "no-result": msg("查詢沒有結果（可能沒有權限）", "no result (perhaps no permission)")}
    out("Docker: " + (texts[status] or "; ".join(f"{d['Type']} {d['Size']} ({msg('可回收', 'reclaimable')} {d['Reclaimable']})" for d in docker)))
    for t in res["tempTop"][:10]:
        out(msg("暫存 ", "Temp ") + f"{fmt_size(t['Bytes']):>10}  {t['LastWrite']}  {t['Path']}")
    for s in ctx.runner.skipped:
        out(msg(f"沒有執行 {s['Name']}（{s['Path']}）：不在本機磁碟或任何人都能改寫", f"Did not run {s['Name']} ({s['Path']}): not on a local disk, or writable by anyone"))
    out(msg("合計", "Total") + f": {fmt_size(sum(r['Bytes'] for r in rows))}")
    return 0


