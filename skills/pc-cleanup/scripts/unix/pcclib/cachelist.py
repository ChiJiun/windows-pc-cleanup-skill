"""快取位置的清單。位置優先看工具自己的環境變數，再用官方文件的預設位置；預設不執行這些工具。

不執行的理由：npm、pnpm、go 等指令查詢時也可能寫紀錄檔或統計檔，corepack 可能下載程式，不符合「掃描唯讀、不連網路」。
要用工具自己的指令查實際位置時，由使用者加上 --tool-queries。
"""
from __future__ import annotations

import os
from dataclasses import dataclass, field

from .allowlist import KNOWN, exact, lookup
from .common import IS_MAC, env_path, norm
from .ctx import Ctx
from .fsutil import fold
from .i18n import msg

CLEAR, OLD_FILES, TRASH, MANUAL = "clear-folder", "clean-old-files", "trash", "manual"


@dataclass
class Entry:
    id: str
    name: str
    path: str
    risk: str
    method: str
    procs: list = field(default_factory=list)
    action: str = CLEAR     # 想要的做法；安全檢查不允許時會改成 manual


def go_env_file(ctx: Ctx) -> dict[str, str]:
    """`go env -w` 寫的設定檔；只取位置相關的三個鍵。"""
    base = env_path("GOENV") or os.path.join(ctx.home, "Library/Application Support" if IS_MAC else ".config", "go", "env")
    if not IS_MAC and not env_path("GOENV") and env_path("XDG_CONFIG_HOME"):
        base = os.path.join(env_path("XDG_CONFIG_HOME"), "go", "env")
    res = {}
    real = ctx.real(base)
    if real:
        try:
            with open(real, encoding="utf-8", errors="surrogateescape") as f:
                for line in f.read(65536).split("\n"):
                    k, _, v = line.partition("=")
                    if k in ("GOCACHE", "GOMODCACHE", "GOPATH") and v.startswith("/"):
                        res[k] = norm(v)
        except OSError:
            pass
    return res


# --tool-queries 才會執行的官方查詢指令（只回傳位置）
TOOL_QUERIES = {
    "pip": ["pip", "cache", "dir"], "uv": ["uv", "cache", "dir"], "npm": ["npm", "config", "get", "cache"],
    "pnpm": ["pnpm", "store", "path"], "yarn": ["yarn", "cache", "dir"], "go-build": ["go", "env", "GOCACHE"],
    "go-mod": ["go", "env", "GOMODCACHE"], "homebrew": ["brew", "--cache"],
}


def query_tool(ctx: Ctx, tool: str) -> str | None:
    r = ctx.runner.run(TOOL_QUERIES[tool], timeout=20)
    line = r.out.strip().split("\n")[-1] if r.ok else ""
    return norm(line) if line.startswith("/") else None


def dev_tool_entries(ctx: Ctx, queries: bool) -> list[Entry]:
    home = ctx.home
    cache = os.path.join(home, "Library/Caches") if IS_MAC else (env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache"))
    xdg_cache = env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache")
    xdg_data = env_path("XDG_DATA_HOME") or os.path.join(home, ".local/share")

    def pick(tool: str, *candidates: str | None) -> str:
        found = query_tool(ctx, tool) if queries else None
        return found or next(c for c in candidates if c)

    goenv = go_env_file(ctx)
    gopath = env_path("GOPATH") or goenv.get("GOPATH") or os.path.join(home, "go")
    npm = pick("npm", env_path("npm_config_cache"), env_path("NPM_CONFIG_CACHE"), os.path.join(home, ".npm"))
    pnpm_home = env_path("PNPM_HOME")
    cargo = env_path("CARGO_HOME") or os.path.join(home, ".cargo")
    gradle = env_path("GRADLE_USER_HOME") or os.path.join(home, ".gradle")
    hf = env_path("HF_HOME") or os.path.join(xdg_cache, "huggingface")
    hf_note = msg("之後用到時要重新下載（模型可能很大；有些模型要重新登入或取得授權）。也可以用 hf cache 指令選擇要刪的模型。不要單獨清 hub/blobs：它是各模型共用的，其他模型也會要重新下載",
                  "downloaded again when needed (models can be large; some need sign-in or approval). The hf cache command can delete selected models. Do not clear hub/blobs alone: it is shared, so other models would be downloaded again too")
    e = [
        Entry("pip", msg("pip 快取", "pip cache"), pick("pip", env_path("PIP_CACHE_DIR"), os.path.join(cache, "pip")), "A", "pip cache purge"),
        Entry("uv", msg("uv 快取", "uv cache"), pick("uv", env_path("UV_CACHE_DIR"), os.path.join(xdg_cache, "uv")), "A",
              msg("uv cache prune（只清沒用到的）或 uv cache clean；官方說明不要直接改這個資料夾", "uv cache prune (unused only) or uv cache clean; the docs say never to modify this folder directly"), action=MANUAL),
        Entry("npm", msg("npm 快取", "npm cache"), os.path.join(npm, "_cacache"), "A", "npm cache clean --force", action=MANUAL),
        Entry("pnpm", msg("pnpm store", "pnpm store"),
              pick("pnpm", os.path.join(pnpm_home, "store") if pnpm_home else None, os.path.join(env_path("XDG_DATA_HOME"), "pnpm/store") if env_path("XDG_DATA_HOME") else None,
                   os.path.join(home, "Library/pnpm/store") if IS_MAC else os.path.join(home, ".local/share/pnpm/store")), "A",
              msg("pnpm store prune（只移除沒有專案用到的套件；和專案的 node_modules 共用硬連結，大小會高估）", "pnpm store prune (removes packages no project uses; shares hard links with node_modules, so the size is overstated)"), action=MANUAL),
        Entry("yarn", msg("Yarn 1 快取", "Yarn 1 cache"), pick("yarn", env_path("YARN_CACHE_FOLDER"), os.path.join(cache, "Yarn" if IS_MAC else "yarn")), "A", "yarn cache clean"),
        Entry("yarn-berry", msg("Yarn 2 以上的全域快取", "Yarn 2+ global cache"), os.path.join(env_path("YARN_GLOBAL_FOLDER") or os.path.join(home, ".yarn/berry"), "cache"), "A", "yarn cache clean --mirror"),
        Entry("cargo", msg("Cargo 下載的套件", "Cargo registry"), os.path.join(cargo, "registry"), "A",
              msg("新版 Cargo 會自動清掉久未使用的下載；要立即清理時，關閉 cargo 與編輯器後由使用者自己刪除 registry/cache 與 registry/src",
                  "recent Cargo versions remove long-unused downloads automatically; to clean now, close cargo and editors and let the user delete registry/cache and registry/src"), action=MANUAL),
        Entry("go-build", msg("Go 建置快取", "Go build cache"), pick("go-build", env_path("GOCACHE"), goenv.get("GOCACHE"), os.path.join(cache, "go-build")), "A", "go clean -cache"),
        Entry("go-mod", msg("Go 模組快取", "Go module cache"), pick("go-mod", env_path("GOMODCACHE"), goenv.get("GOMODCACHE"), os.path.join(gopath.split(":")[0], "pkg/mod")), "A",
              msg("go clean -modcache（檔案是唯讀的，不要直接刪）", "go clean -modcache (files are read-only; do not delete them directly)"), action=MANUAL),
        Entry("gradle", msg("Gradle 快取", "Gradle caches"), os.path.join(gradle, "caches"), "A",
              msg("Gradle 會自動清理；要立即清理時先 gradle --stop，再由使用者自己刪除", "Gradle cleans it automatically; to clean now run gradle --stop, then let the user delete it"), action=MANUAL),
        Entry("maven", msg("Maven 本機套件庫", "Maven local repository"), os.path.join(home, ".m2/repository"), "B",
              msg("在專案執行 mvn dependency:purge-local-repository；整個刪除會連 mvn install 裝在本機的套件一起消失",
                  "run mvn dependency:purge-local-repository in a project; deleting it all also removes packages that exist only locally (mvn install)"), action=MANUAL),
        Entry("hf-hub", "Hugging Face hub", env_path("HF_HUB_CACHE") or os.path.join(hf, "hub"), "B", hf_note),
        Entry("hf-xet", "Hugging Face xet", env_path("HF_XET_CACHE") or os.path.join(hf, "xet"), "B",
              msg("上傳到一半的續傳紀錄也在裡面；上傳都完成後可以整個刪除", "it also holds resume data for unfinished uploads; it can be removed entirely once uploads are done")),
        Entry("hf-assets", "Hugging Face assets", env_path("HF_ASSETS_CACHE") or os.path.join(hf, "assets"), "B",
              msg("由各個函式庫自己決定放什麼，不一定能重新下載；先看裡面是什麼，確定不需要時用 trash", "each library decides what goes here, so it may not be downloadable again; look inside first, and use trash if it is not needed"), action=TRASH),
    ]
    brew = env_path("HOMEBREW_CACHE")
    if IS_MAC or brew or ctx.isdir(os.path.join(cache, "Homebrew")):
        e.append(Entry("homebrew", msg("Homebrew 下載快取", "Homebrew download cache"), pick("homebrew", brew, os.path.join(cache, "Homebrew")), "A",
                       msg("brew cleanup -s（先用 brew cleanup -n 看會刪什麼）", "brew cleanup -s (run brew cleanup -n first to see what would be removed)")))
    return e


def app_entries(ctx: Ctx) -> list[Entry]:
    """瀏覽器、編輯器與常見桌面程式的快取。只列快取資料夾，不列設定檔。"""
    home = ctx.home
    how = msg("關閉程式後用 clear-folder", "close the app, then use clear-folder")
    xdg_cache = env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache")
    xdg_conf = env_path("XDG_CONFIG_HOME") or os.path.join(home, ".config")
    cache = os.path.join(home, "Library/Caches") if IS_MAC else xdg_cache
    res = []
    for k in KNOWN:
        if k.env:
            continue  # 由 dev_tool_entries 依環境變數列出
        for n, rel in enumerate(k.mac if IS_MAC else k.linux):
            top, _, rest = rel.partition("/")
            base = os.path.join({".cache": xdg_cache, ".config": xdg_conf}.get(top, os.path.join(home, top)), rest)
            method = msg(*k.method) if k.method else how
            for sub in k.subs or ("",):
                i = f"{k.id}-{sub.lower().replace(' ', '-')}" if sub else k.id + (f"-{n + 1}" if n else "")
                name = f"{k.name} {sub}" if sub else msg(f"{k.name} 快取", f"{k.name} cache")
                res.append(Entry(i, name, os.path.join(base, sub) if sub else base, k.risk, method, list(k.procs)))
    res.append(Entry("jetbrains", msg("JetBrains IDE 快取與索引", "JetBrains IDE caches and indexes"), os.path.join(cache, "JetBrains"), "B",
                     msg("在 IDE 用 File > Invalidate Caches，或 Help > Delete Leftover IDE Directories；裡面可能有本機歷程（Local History），不要直接刪",
                         "use File > Invalidate Caches or Help > Delete Leftover IDE Directories in the IDE; it may hold Local History, so do not delete it directly"), action=MANUAL))
    res.append(Entry("playwright", msg("Playwright 瀏覽器", "Playwright browsers"), env_path("PLAYWRIGHT_BROWSERS_PATH") or os.path.join(cache, "ms-playwright"), "B",
                     "npx playwright uninstall", action=MANUAL))
    if IS_MAC:
        dev = os.path.join(home, "Library/Developer")
        res += [
            Entry("xcode-archives", "Xcode Archives", os.path.join(dev, "Xcode/Archives"), "B",
                  msg("在 Xcode 的 Window > Organizer 刪除不需要的封存；已上架版本的封存含 dSYM，刪掉就無法解析當機紀錄",
                      "delete unneeded archives in Xcode > Window > Organizer; archives of released versions hold the dSYMs needed to read crash logs"), action=MANUAL),
            Entry("xcode-devicesupport", "Xcode iOS DeviceSupport", os.path.join(dev, "Xcode/iOS DeviceSupport"), "B",
                  msg("確認不再偵錯那些 iOS 版本後，由使用者在 Finder 刪除個別資料夾；接上裝置時會重新產生", "once those iOS versions are no longer debugged, the user can delete individual folders in Finder; regenerated when a device is connected"), action=MANUAL),
            Entry("simulators", msg("iOS 模擬器裝置", "iOS simulator devices"), os.path.join(dev, "CoreSimulator/Devices"), "B",
                  msg("xcrun simctl delete unavailable（刪掉已無法使用的模擬器），或在 Xcode 的 Devices and Simulators 個別刪除；裡面有測試資料",
                      "xcrun simctl delete unavailable (removes simulators that can no longer run), or delete them one by one in Xcode; they hold test data"), action=MANUAL),
            Entry("simulator-caches", msg("iOS 模擬器快取", "iOS simulator caches"), os.path.join(dev, "CoreSimulator/Caches"), "B",
                  msg("關閉 Xcode 與模擬器後由使用者自己處理", "let the user handle it after closing Xcode and Simulator"), action=MANUAL),
            Entry("user-logs", msg("使用者紀錄檔", "User logs"), os.path.join(home, "Library/Logs"), "B",
                  msg("紀錄檔刪了不會重新產生，所以不永久刪除；不需要的個別資料夾用 trash，正在排查當機時先保留", "logs are not regenerated, so they are not deleted permanently; use trash on single folders that are not needed, and keep them while investigating a crash"),
                  action=MANUAL),
        ]
        tmp = env_path("TMPDIR")
        if tmp:
            res.append(Entry("temp", msg("使用者暫存資料夾（TMPDIR）", "User temp folder (TMPDIR)"), tmp, "A",
                             msg("用 clean-old-files 刪除超過 7 天沒變動的檔案；macOS 也會自動清理", "use clean-old-files for files unchanged for 7 days; macOS also cleans it"), action=OLD_FILES))
    return res


def leftovers(ctx: Ctx, known: list[str]) -> list[Entry]:
    """快取位置裡沒有列在上面的資料夾，每個一項。Flatpak 與 snap 的也在這裡：裡面的位置和 ~/.cache 相同，認得的照樣可以清。"""
    home = ctx.home
    dot, lib = (".cache",), ("library", "caches")
    roots = [(env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache"), dot, "", [])]
    if IS_MAC:
        roots.append((os.path.join(home, "Library/Caches"), lib, "", []))
    else:
        for base, tails in ((".var/app", ("cache",)), ("snap", None)):
            for app in _names(ctx.real(os.path.join(home, base))):
                top = os.path.join(home, base, app)
                for t in tails or [f"{rev}/.cache" for rev in _names(ctx.real(top))]:
                    roots.append((os.path.join(top, t), dot, app, [app, app.split(".")[-1]]))
    res = []
    for r, std, app, procs in roots:
        for n in _names(ctx.real(r)):
            p = os.path.join(r, n)
            for q, rel in _deeper(ctx, p, n, std):
                if any(k == q or k.startswith(q + "/") for k in known):
                    continue
                k = lookup((*std, *exact(rel).split("/")))
                label = msg(f"{rel} 的快取", f"{rel} cache") + (msg(f"（{app}）", f" ({app})") if app else "")
                i = f"other:{os.path.relpath(r, home)}/{rel}"
                if k and not k.env:
                    res.append(Entry(i, label, q, k.risk, msg(*k.method) if k.method else msg("關閉程式後用 clear-folder", "close the app, then use clear-folder"), procs + list(k.procs)))
                elif k:
                    res.append(Entry(i, label, q, k.risk, msg("用 clear-folder；", "use clear-folder; ") + msg(*k.why), procs))
                else:
                    how = msg("不認得這個快取，請自行確認是哪個程式的、能不能重建。確定不需要時，關閉那個程式後用 trash 移到垃圾桶（可以還原）",
                              "not a known cache: check which app it belongs to and whether it can be rebuilt. If it is not needed, close that app and use trash (it can be restored)")
                    # 沒有對照表，用資料夾名稱當程式名稱猜一次；com.vendor.app 取最後一段
                    res.append(Entry(i, label, q, "B", how, procs or sorted({n, n.split(".")[-1]}), TRASH))
    return res


def _deeper(ctx: Ctx, path: str, name: str, std: tuple) -> list[tuple[str, str]]:
    """名單裡的位置還要再往下一層時（google/Chrome、mozilla/firefox、huggingface/hub 等），把裡面的資料夾分開列。"""
    here = (*std, exact(name))
    vendor = fold(name) == "google" or any(len(p) > len(here) and p[:len(here)] == here for k in KNOWN for p in k.paths)
    kids = _names(ctx.real(path)) if vendor else []
    return [(os.path.join(path, x), f"{name}/{x}") for x in kids] or [(path, name)]


def all_entries(ctx: Ctx) -> list[Entry]:
    """掃描會列出的全部快取。"""
    res = dev_tool_entries(ctx, False) + app_entries(ctx)
    return res + leftovers(ctx, [e.path for e in res])


def _names(real: str | None) -> list[str]:
    if not real:
        return []
    try:
        with os.scandir(real) as it:
            return sorted(e.name for e in it if e.is_dir(follow_symlinks=False))
    except OSError:
        return []
