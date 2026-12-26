"""scan-large-items：大型檔案與各資料夾的實際占用。唯讀；不跨掛載點，所以每個本機磁碟各掃一次。"""
from __future__ import annotations

import os
import time

from .common import IS_MAC, fmt_size, is_root, iso, now_iso, out, save_json
from .ctx import Ctx
from .fsutil import Tally, WalkStats, disks, is_dataless, is_under, walk
from .i18n import msg

_DATA = "/System/Volumes/Data"
_FIRMLINKED = ("Users", "Applications", "Library", "private", "opt")


def display_path(p: str) -> str:
    """macOS：資料卷宗裡的位置換成平常看到的路徑（/System/Volumes/Data/Users -> /Users）。"""
    if IS_MAC and p.startswith(_DATA + "/") and p[len(_DATA) + 1:].split("/")[0] in _FIRMLINKED:
        return p[len(_DATA):]
    return p


def is_system_file(p: str) -> bool:
    p = display_path(p)
    return any(is_under(p, r) for r in ("/usr", "/lib", "/lib64", "/bin", "/sbin", "/boot", "/etc", "/var", "/System", "/Library", "/private/var/db",
                                        "/private/var/vm", "/swapfile", "/swap.img", "/snap", "/opt"))


def default_roots(ctx: Ctx) -> list[str]:
    if IS_MAC:
        return [_DATA if ctx.mounts.is_point(_DATA) else "/"] + [d["Drive"] for d in disks(ctx.mounts) if d["Drive"] != "/"]
    roots = [d["Drive"] for d in disks(ctx.mounts)]
    home = ctx.real(ctx.home)
    if home:
        point = ctx.mounts.find(home).point  # /home 是另一個掛載點或 btrfs 子磁碟區時，容量清單裡可能沒有
        if point not in roots:
            roots.append(point)
    return roots


def scan_large(args, session: str) -> int:
    ctx, t0 = Ctx(session), time.monotonic()
    min_bytes = args.min_size_mb << 20
    asked = args.roots or default_roots(ctx)
    roots, skipped = [], []
    for r in asked:
        real = ctx.real(os.path.abspath(r))
        if not real or not os.path.isdir(real):
            skipped.append({"Path": r, "Reason": "missing-or-not-local"})
        elif any(is_under(real, x) and ctx.mounts.find(real) is ctx.mounts.find(x) for x in roots):
            skipped.append({"Path": r, "Reason": "duplicate"})
        else:
            roots.append(real)
    large, folders, totals = [], [], []
    for i, root in enumerate(roots):
        # 時間平均分給剩下的磁碟，避免第一個就用完
        left = args.max_seconds - (time.monotonic() - t0)
        start = time.monotonic()
        stats, tally, sums = WalkStats(), Tally(), {}
        cloud_files = cloud_bytes = 0
        base = root.rstrip("/")
        for path, depth, _dirs, files in walk(root, ctx.mounts, stats, start + max(1.0, left / (len(roots) - i))):
            size = 0
            for n, st in files:
                if is_dataless(st):
                    cloud_files += 1
                    cloud_bytes += st.st_size
                b = tally.add(st)
                size += b
                if b >= min_bytes:
                    p = f"{path.rstrip('/')}/{n}"
                    large.append({"Path": display_path(p), "Bytes": b, "LastWrite": iso(st.st_mtime), "SystemFile": is_system_file(p)})
            parts = path[len(base):].strip("/").split("/") if path != root else []
            for d in range(1, min(len(parts), args.max_depth) + 1):
                rec = sums.setdefault("/".join(parts[:d]), [0, 0])
                rec[0] += size
                rec[1] += len(files)
        for rel, (b, n) in sums.items():
            if b >= min_bytes:
                p = f"{base}/{rel}"
                folders.append({"Parent": display_path(os.path.dirname(p)), "Path": display_path(p), "Depth": rel.count("/") + 1, "Bytes": b, "Files": n})
        totals.append({
            "Root": display_path(root), "Bytes": tally.bytes, "Files": tally.files, "Dirs": stats.dirs, "UnreadableDirs": stats.errors,
            "SkippedLinks": stats.links, "SkippedMounts": stats.mounts, "CloudOnlyBytes": cloud_bytes, "CloudOnlyFiles": cloud_files, "Truncated": stats.truncated,
            "Seconds": round(time.monotonic() - start, 1), "UnreadableSamples": [display_path(s) for s in stats.samples[:10]],
        })
    large.sort(key=lambda x: -x["Bytes"])
    folders.sort(key=lambda x: -x["Bytes"])
    notes = [msg("大小是實際占用的空間；硬連結只算一次。讀不到的資料夾不在數字裡，所以是下限。", "Sizes are allocated space; hard links are counted once. Unreadable folders are not included, so sizes are lower bounds.")]
    if IS_MAC:
        notes.append(msg("APFS 的複製檔（clone）和快照會共用空間，加總可能大於實際占用。沒有「完整磁碟取用權限」時，郵件、照片等資料夾讀不到。",
                         "APFS clones and snapshots share space, so the sum may exceed real usage. Without Full Disk Access, folders such as Mail and Photos cannot be read."))
    save_json(session, "large-items.json", {
        "collectedAt": now_iso(), "roots": [display_path(r) for r in roots], "minSizeMB": args.min_size_mb, "skippedRoots": skipped, "isAdmin": is_root(),
        "durationSeconds": round(time.monotonic() - t0, 1), "largeFiles": large[:max(args.top, 200)], "rootFolders": folders[:max(args.top, 300)],
        "rootTotals": totals, "notes": notes})
    for t in totals:
        extra = msg("，時間到所以沒掃完", ", stopped at the time limit") if t["Truncated"] else ""
        out(msg(f"{t['Root']}：{fmt_size(t['Bytes'])}，{t['Files']:,} 個檔案，讀不到 {t['UnreadableDirs']:,} 個項目{extra}（{t['Seconds']} 秒）",
                f"{t['Root']}: {fmt_size(t['Bytes'])}, {t['Files']:,} files, {t['UnreadableDirs']:,} unreadable items{extra} ({t['Seconds']}s)"))
    out(msg(f"最大的資料夾（往下 {args.max_depth} 層，上下層會重複計算）:", f"Largest folders (down to {args.max_depth} levels; parents include children):"))
    for f in folders[:args.top]:
        out(f"  {fmt_size(f['Bytes']):>10}  {f['Path']}")
    out(msg(f"{args.min_size_mb} MB 以上的檔案:", f"Files of {args.min_size_mb} MB or more:"))
    for f in large[:args.top]:
        out(f"  {fmt_size(f['Bytes']):>10}  {f['LastWrite']}  {f['Path']}" + (msg("  [系統檔，不要刪]", "  [system file, do not delete]") if f["SystemFile"] else ""))
    for s in skipped:
        out(msg(f"略過 {s['Path']}（不存在、不在本機磁碟或重複）", f"Skipped {s['Path']} (missing, not on a local disk, or duplicate)"))
    for n in notes:
        out(n)
    return 0
