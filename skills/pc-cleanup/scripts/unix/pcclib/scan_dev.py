"""scan-dev-artifacts：開發產物、AI 工具的暫存 session、大型映像檔。

只看檔案名稱、大小與時間：不執行 git，也不讀專案檔案的內容。只列出；要移除時用 trash 或 Method 的指令。
"""
from __future__ import annotations

import fnmatch
import os
import re
import stat
import time

from .common import env_path, fmt_size, is_root, iso, now_iso, out, pad, save_json
from .ctx import Ctx
from .fsutil import WalkStats, fold, is_under, list_dir, measure, walk
from .guard import find_git
from .i18n import msg

LOCKFILES = ("package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb")
IMAGE_EXT = (".img", ".iso", ".vhd", ".vhdx", ".vmdk", ".vdi", ".qcow2", ".raw", ".wim", ".dmg", ".ova", ".utm")
ARCHIVE_EXT = (".zip", ".7z", ".rar", ".tar", ".tgz", ".gz", ".xz", ".zst", ".bz2", ".xip")

# 家目錄第一層裡由工具或系統自己管理的資料夾：快取由 scan-cleanup-targets 處理，這裡不進去
MANAGED_TOP = {"library", "snap", "applications"}
DOT_ALLOWED = {".virtualenvs", ".venvs", ".worktrees"}


def _rules():
    """（資料夾名稱, 同層要有的檔案, 種類, 風險, 做法, 顯示名稱）。同層檔案是空的時候只看名稱。"""
    def rebuild(cmd: str) -> str:
        return msg(f"用 trash 移到垃圾桶；之後用 {cmd} 重新產生", f"move it with trash; regenerate with {cmd}")
    return [
        ("node_modules", ("package.json",), "node-modules", "B", rebuild("npm ci / pnpm install / yarn install"), "node_modules"),
        ("target", ("Cargo.toml",), "rust-target", "A", msg("在專案執行 cargo clean", "run cargo clean in the project"), "Rust target"),
        ("target", ("pom.xml", "build.sbt"), "project-artifact", "B", rebuild("mvn package / sbt compile"), "Maven／sbt target"),
        ("__pycache__", (), "python-cache", "A", rebuild("python"), "__pycache__"),
        (".pytest_cache", (), "python-cache", "A", rebuild("pytest"), ".pytest_cache"),
        (".mypy_cache", (), "python-cache", "A", rebuild("mypy"), ".mypy_cache"),
        (".ruff_cache", (), "python-cache", "A", rebuild("ruff"), ".ruff_cache"),
        (".tox", ("tox.ini", "pyproject.toml", "setup.cfg"), "project-artifact", "B", rebuild("tox"), ".tox"),
        (".next", ("package.json",), "web-build", "A", rebuild("npm run build"), ".next"),
        (".nuxt", ("package.json",), "web-build", "A", rebuild("npm run build"), ".nuxt"),
        (".turbo", ("package.json",), "web-build", "A", rebuild("npm run build"), ".turbo"),
        (".svelte-kit", ("package.json",), "web-build", "B", rebuild("npm run build"), ".svelte-kit"),
        (".angular", ("package.json",), "web-build", "B", rebuild("npm run build"), ".angular"),
        (".parcel-cache", ("package.json",), "web-build", "B", rebuild("npm run build"), ".parcel-cache"),
        (".gradle", ("build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"), "gradle", "A", rebuild("gradle build"), ".gradle"),
        ("build", ("build.gradle", "build.gradle.kts", "CMakeLists.txt", "pubspec.yaml", "setup.py", "pyproject.toml", "package.json", "meson.build"), "build-output", "B",
         rebuild(msg("專案的建置指令", "the project's build command")), "build"),
        ("dist", ("package.json", "setup.py", "pyproject.toml"), "build-output", "B", rebuild(msg("專案的建置指令", "the project's build command")), "dist"),
        ("bin", ("*.csproj", "*.fsproj", "*.vbproj"), "project-artifact", "B", rebuild("dotnet build"), ".NET bin"),
        ("obj", ("*.csproj", "*.fsproj", "*.vbproj"), "project-artifact", "B", rebuild("dotnet build"), ".NET obj"),
        (".dart_tool", ("pubspec.yaml",), "project-artifact", "B", rebuild("dart pub get"), ".dart_tool"),
        ("vendor", ("composer.json",), "project-artifact", "B", rebuild("composer install"), "PHP vendor"),
        ("Pods", ("Podfile",), "project-artifact", "B", rebuild("pod install"), "CocoaPods"),
        (".build", ("Package.swift",), "project-artifact", "B", rebuild("swift build"), "SwiftPM .build"),
        ("Library", ("ProjectSettings",), "project-artifact", "B", rebuild("Unity"), "Unity Library"),
        (".terraform", (), "project-artifact", "B", rebuild("terraform init"), ".terraform"),
        (".zig-cache", ("build.zig",), "project-artifact", "B", rebuild("zig build"), ".zig-cache"),
    ]


def match(name: str, siblings: set[str], children: set[str], rules) -> tuple | None:
    """依名稱與同層檔案判斷這個資料夾是不是產物。children 是它自己第一層的名稱。"""
    if "pyvenv.cfg" in children:
        return ("python-venv", "B", msg("先在環境裡執行 pip freeze > requirements.txt 留下清單，再用 trash；之後用 python3 -m venv 重建",
                                        "save the list first with pip freeze > requirements.txt, then use trash; rebuild with python3 -m venv"), "Python venv")
    for n, need, kind, risk, method, label in rules:
        if n == name and (not need or any(fnmatch.filter(siblings, x) for x in need)):
            if kind == "node-modules":
                risk = "A" if any(x in siblings for x in LOCKFILES) else "B"
            return kind, risk, method, label
    if name == "target" and (".rustc_info.json" in children or "CACHEDIR.TAG" in children):
        return "rust-target", "A", msg("在專案執行 cargo clean", "run cargo clean in the project"), "Rust target"
    if "CACHEDIR.TAG" in children:
        return ("tagged-cache", "B", msg("CACHEDIR.TAG 表示可以重新產生，但可能由多個專案共用；先確認是哪個工具在用", "CACHEDIR.TAG means it can be regenerated, but several projects may share it; check which tool uses it"),
                "CACHEDIR.TAG")
    return None


def _reasons(ctx: Ctx, path: str, project: str | None, newest: float, hours: int) -> list[str]:
    text = {"cwd": msg("工作目錄在這裡", "working folder is here"), "exe": msg("正在執行裡面的程式", "running a program inside it"),
            "cmd": msg("命令列指向這裡", "its command line points here"), "project": msg("在這個專案裡執行", "running in this project")}
    res = [f"{p.app} (PID {p.pid}): {text[why]}" for p, why in ctx.usage.users_of(path, project)]
    if newest and time.time() - newest < hours * 3600:
        res.append(msg(f"{hours} 小時內有寫入", f"written within {hours} hours"))
    return res


def _item(ctx: Ctx, args, category: str, kind: str, name: str, path: str, project: str | None, risk: str, method: str, check: list[str], repo: str | None) -> dict:
    tally, st = measure(path, ctx.mounts)
    repos = find_git(path, ctx.mounts) if os.path.isdir(path) else []
    if repos:
        check = [msg(f"裡面有 {len(repos)} 個 git 專案，先由使用者確認都已推送", f"it contains {len(repos)} git repositories; the user must check they are pushed")] + check
        risk = "B"
    # 只看檔案的時間：資料夾時間會因為列舉或刪除檔案而變動
    used = _reasons(ctx, path, project, tally.newest, args.recent_hours)
    return {
        "Category": category, "Kind": kind, "Name": name, "Path": path, "Project": project or "", "Bytes": tally.bytes, "ReclaimableBytes": tally.reclaimable,
        "Files": tally.files, "LastWrite": iso(tally.newest), "InUse": bool(used), "InUseReasons": used, "Risk": risk, "Method": method, "CheckBefore": check,
        "Extra": {"containsGitRepos": repos, "unreadableItems": st.errors}, "InGitRepo": bool(repo), "GitRepo": repo or "",
    }


def _dev_items(ctx: Ctx, args, roots: list[str], deadline: float):
    rules, items, images, skipped, walks = _rules(), [], [], [], []
    names = {r[0] for r in rules} | {"venv", ".venv", "env"}
    home = ctx.real(ctx.home) or ctx.home
    done: list[str] = []
    for root in roots:
        stats, repos = WalkStats(), {}
        for path, _depth, dirs, files in walk(root, ctx.mounts, stats, deadline, args.max_depth):
            sib = {n for n, _ in files} | {n for n, _ in dirs}
            repo = path if ".git" in sib else repos.get(os.path.dirname(path))
            repos[path] = repo
            for n, st in files:
                low = n.lower()
                size = st.st_blocks * 512
                if (low.endswith(IMAGE_EXT) and size >= args.min_image_mb << 20) or (low.endswith(ARCHIVE_EXT) and size >= args.min_archive_mb << 20):
                    images.append((f"{path.rstrip('/')}/{n}", repo))
            keep = []
            for n, st in dirs:
                p = f"{path.rstrip('/')}/{n}"
                if n == ".git" or any(is_under(p, d) for d in done):
                    continue
                low = fold(n)
                if path == home and (low in MANAGED_TOP or (n.startswith(".") and n not in DOT_ALLOWED and n not in names)):
                    skipped.append({"Param": "Roots", "Path": p, "Reason": msg("由工具或系統自己管理", "managed by a tool or the system"), "Code": "tool-managed"})
                    continue
                if low in (".trash", ".cache", ".git", "pccleanup") or n.endswith((".app", ".photoslibrary")):
                    continue
                hit = None
                kids = list_dir(p, ctx.mounts, WalkStats(), None)
                children = {x for x, _ in kids[1]} if kids else set()
                if n in names or children & {"pyvenv.cfg", "CACHEDIR.TAG"}:
                    hit = match(n, sib - {n}, children, rules)
                if not hit:
                    if n != "node_modules":  # 沒有 package.json 的 node_modules 是程式的一部分，也不往裡面找
                        keep.append((n, st))
                    continue
                kind, risk, method, label = hit
                check = []
                if kind == "node-modules" and risk == "B":
                    check.append(msg("沒有 lockfile，重新安裝的版本可能不同", "no lockfile, so reinstalled versions may differ"))
                if kind in ("build-output", "project-artifact"):
                    check.append(msg("確認裡面沒有手動放進去、已提交或還要用的成品", "make sure it holds nothing added by hand, committed, or still needed"))
                    if not repo:
                        check.append(msg("不在 git 專案裡：可能是已安裝程式的一部分", "not in a git repository: it may be part of an installed program"))
                items.append(_item(ctx, args, "dev-build", kind, label, p, path, risk, method, check, repo))
            dirs[:] = keep
        walks.append({"Root": root, "Dirs": stats.dirs, "UnreadableDirs": stats.errors, "SkippedMounts": stats.mounts, "Truncated": stats.truncated})
        done.append(root)
    for p, repo in images:
        items.append(_item(ctx, args, "image", "disk-image" if p.lower().endswith(IMAGE_EXT) else "archive", os.path.basename(p), p, None, "B",
                           msg("確認不再需要後用 trash，或搬到外接硬碟", "use trash once it is no longer needed, or move it to an external drive"),
                           [msg("可能是虛擬機的磁碟；先在虛擬機軟體裡確認", "it may be a virtual machine's disk; check in the VM app first") if p.lower().endswith(IMAGE_EXT)
                            else msg("確認已經解壓縮過，或之後不需要再用", "check that it has been extracted or is no longer needed")], repo))
    return items, skipped, walks


def claude_temp_roots(ctx: Ctx) -> list[str]:
    """Claude Code 的暫存位置：<暫存>/claude-<uid>（https://code.claude.com/docs/en/env-vars 的 CLAUDE_CODE_TMPDIR）。"""
    uid, res = os.getuid(), []
    for base in (env_path("CLAUDE_CODE_TMPDIR"), "/tmp", env_path("TMPDIR")):
        for n in (f"claude-{uid}", "claude"):
            real = ctx.real(os.path.join(base, n)) if base else None
            if real and real not in res and os.path.isdir(real) and os.lstat(real).st_uid == uid:
                res.append(real)
    return res


def _sessions(ctx: Ctx, args) -> list[dict]:
    items = []
    for root in claude_temp_roots(ctx):
        for proj, _ in (list_dir(root, ctx.mounts, WalkStats(), None) or ([], []))[0]:
            for sid, _st in (list_dir(f"{root}/{proj}", ctx.mounts, WalkStats(), None) or ([], []))[0]:
                if not re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", sid):
                    continue
                it = _item(ctx, args, "ai-workspace", "claude-session", f"Claude session {sid[:8]}", f"{root}/{proj}/{sid}", None, "B",
                           msg("確認這個 session 已結束、裡面的檔案不需要後，用 trash 或 clear-folder 處理這一個資料夾", "once this session has ended and its files are not needed, use trash or clear-folder on this one folder"),
                           [msg("裡面可能有下載的檔案或 git worktree", "it may contain downloads or git worktrees")], None)
                it["Extra"]["projectFolder"] = proj
                items.append(it)
    return items


def scan_dev(args, session: str) -> int:
    ctx, t0 = Ctx(session), time.monotonic()
    roots, skipped = [], []
    for r in args.roots or [ctx.home]:
        real = ctx.real(os.path.abspath(r))
        if real and stat.S_ISDIR(os.lstat(real).st_mode):
            roots.append(real)
        else:
            skipped.append({"Param": "Roots", "Path": r, "Reason": msg("不存在或不在本機磁碟", "missing or not on a local disk"), "Code": "missing"})
    roots.sort(key=len)
    items, more, walks = _dev_items(ctx, args, roots, t0 + args.max_seconds)
    items += _sessions(ctx, args)
    big = [i for i in items if i["Bytes"] >= args.min_item_mb << 20]
    small: dict = {}
    for i in items:
        if i["Bytes"] < args.min_item_mb << 20:
            s = small.setdefault(i["Kind"], {"Kind": i["Kind"], "Label": i["Name"], "Count": 0, "Bytes": 0})
            s["Count"] += 1
            s["Bytes"] += i["Bytes"]
    big.sort(key=lambda i: -i["Bytes"])

    def total(key: str) -> dict:
        d: dict = {}
        for i in big:
            d[i[key]] = d.get(i[key], 0) + i["Bytes"]
        return d
    notes = [msg("沒有執行 git，也沒有讀專案檔案的內容；是否已推送請使用者自己確認。", "git was not run and project files were not read; the user must check whether work is pushed."),
             msg("pnpm、uv 的套件和全域快取共用硬連結，刪除後實際釋放的空間可能比較少（看 ReclaimableBytes）。", "pnpm and uv share hard links with their global cache, so less space may be freed (see ReclaimableBytes).")]
    save_json(session, "dev-artifacts.json", {
        "collectedAt": now_iso(), "roots": roots, "maxDepth": args.max_depth, "recentHours": args.recent_hours, "minImageMB": args.min_image_mb,
        "minArchiveMB": args.min_archive_mb, "minItemMB": args.min_item_mb, "isAdmin": is_root(), "durationSeconds": round(time.monotonic() - t0, 1),
        "totals": {"bytes": sum(i["Bytes"] for i in big), "byCategory": total("Category"), "byRisk": total("Risk"),
                   "inUseBytes": sum(i["Bytes"] for i in big if i["InUse"]), "inUseCount": sum(1 for i in big if i["InUse"])},
        "items": big, "smallItems": sorted(small.values(), key=lambda s: -s["Bytes"]), "walk": walks, "skippedPaths": skipped + more,
        "processesWithReadableCwd": len(ctx.usage.cwd), "notes": notes})
    out(msg(f"開發產物：{len(big)} 項，合計 {fmt_size(sum(i['Bytes'] for i in big))}（只列出，沒有刪除任何東西）", f"Dev artifacts: {len(big)} items, {fmt_size(sum(i['Bytes'] for i in big))} in total (listed only, nothing was deleted)"))
    for i in big[:args.top]:
        out(f"{fmt_size(i['Bytes']):>10}  {i['Risk']}  {i['LastWrite']:<16}  {pad(i['Name'], 20)} {i['Path']}")
        if i["InUse"]:
            out("            " + msg("使用中，不要動：", "In use, do not touch: ") + "; ".join(i["InUseReasons"][:3]))
        for c in i["CheckBefore"]:
            out("            " + msg("先確認：", "Check first: ") + c)
    for s in sorted(small.values(), key=lambda s: -s["Bytes"])[:10]:
        out(msg(f"另有 {s['Count']} 個小型 {s['Label']}（{s['Kind']}），合計 {fmt_size(s['Bytes'])}", f"Plus {s['Count']} small {s['Label']} ({s['Kind']}), {fmt_size(s['Bytes'])} in total"))
    if any(w["Truncated"] for w in walks):
        out(msg("時間到，沒有掃完；可以加大 --max-seconds 或用 --roots 指定範圍。", "Stopped at the time limit; raise --max-seconds or narrow the range with --roots."))
    for n in notes:
        out(n)
    return 0
