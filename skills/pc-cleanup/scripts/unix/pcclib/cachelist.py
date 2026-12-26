"""快取位置的清單。位置優先看工具自己的環境變數，再用官方文件的預設位置；預設不執行這些工具。

不執行的理由：npm、pnpm、go 等指令查詢時也可能寫紀錄檔或統計檔，corepack 可能下載程式，不符合「掃描唯讀、不連網路」。
要用工具自己的指令查實際位置時，由使用者加上 --tool-queries。
"""
from __future__ import annotations

import os
from dataclasses import dataclass, field

from .common import IS_MAC, env_path
from .ctx import Ctx
from .i18n import msg

CLEAR, OLD_FILES, MANUAL = "clear-folder", "clean-old-files", "manual"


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
                        res[k] = os.path.normpath(v)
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
    return os.path.normpath(line) if line.startswith("/") else None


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
    hf_note = msg("之後用到時要重新下載（模型可能很大；有些模型要重新登入或取得授權）。也可以用 hf cache 指令選擇要刪的模型",
                  "downloaded again when needed (models can be large; some need sign-in or approval). The hf cache command can delete selected models")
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
        Entry("hf-xet", "Hugging Face xet", env_path("HF_XET_CACHE") or os.path.join(hf, "xet"), "B", hf_note),
        Entry("hf-assets", "Hugging Face assets", env_path("HF_ASSETS_CACHE") or os.path.join(hf, "assets"), "B", hf_note),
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
    cache = os.path.join(home, "Library/Caches") if IS_MAC else (env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache"))
    conf = os.path.join(home, "Library/Application Support") if IS_MAC else (env_path("XDG_CONFIG_HOME") or os.path.join(home, ".config"))
    res = []
    # （識別碼, 名稱, macOS 的位置, Linux 的位置, 程式名稱）；位置來自 Chromium 的 user_data_dir 文件，Firefox 等是常見位置
    browsers = [
        ("chrome", "Google Chrome", "Google/Chrome", "google-chrome", ["Google Chrome", "chrome", "google-chrome"]),
        ("chromium", "Chromium", "Chromium", "chromium", ["Chromium", "chromium", "chrome", "chromium-browser"]),
        ("edge", "Microsoft Edge", "Microsoft Edge", "microsoft-edge", ["Microsoft Edge", "msedge", "microsoft-edge"]),
        ("brave", "Brave", "BraveSoftware/Brave-Browser", "BraveSoftware/Brave-Browser", ["Brave Browser", "brave", "brave-browser"]),
        ("vivaldi", "Vivaldi", "Vivaldi", "vivaldi", ["Vivaldi", "vivaldi-bin", "vivaldi"]),
        ("firefox", "Firefox", "Firefox", "mozilla/firefox", ["firefox", "Firefox", "firefox-bin"]),
    ]
    for i, name, mac, linux, procs in browsers:
        res.append(Entry(i, msg(f"{name} 快取", f"{name} cache"), os.path.join(cache, mac if IS_MAC else linux), "A", how, procs))
    if not IS_MAC:
        for i, name, rel, procs in (
                ("firefox-snap", "Firefox (snap)", "snap/firefox/common/.cache", ["firefox"]),
                ("chromium-snap", "Chromium (snap)", "snap/chromium/common/.cache", ["chrome", "chromium"]),
                ("firefox-flatpak", "Firefox (Flatpak)", ".var/app/org.mozilla.firefox/cache", ["firefox", "firefox-bin"]),
                ("chrome-flatpak", "Google Chrome (Flatpak)", ".var/app/com.google.Chrome/cache", ["chrome"])):
            res.append(Entry(i, msg(f"{name} 快取", f"{name} cache"), os.path.join(home, rel), "A", how, procs))
    electron = [
        ("vscode", "VS Code", "Code", ["Visual Studio Code", "code", "Code", "Electron"]),
        ("vscode-insiders", "VS Code Insiders", "Code - Insiders", ["Visual Studio Code - Insiders", "code-insiders"]),
        ("vscodium", "VSCodium", "VSCodium", ["VSCodium", "codium"]),
        ("cursor", "Cursor", "Cursor", ["Cursor", "cursor"]),
        ("windsurf", "Windsurf", "Windsurf", ["Windsurf", "windsurf"]),
        ("slack", "Slack", "Slack", ["Slack", "slack"]),
        ("discord", "Discord", "discord", ["Discord", "discord"]),
        ("claude-desktop", "Claude Desktop", "Claude", ["Claude", "claude-desktop"]),
    ]
    for i, name, folder, procs in electron:
        for sub in ("Cache", "Code Cache", "GPUCache", "CachedData", "CachedExtensionVSIXs"):
            res.append(Entry(f"{i}-{sub.lower().replace(' ', '-')}", f"{name} {sub}", os.path.join(conf, folder, sub), "A", how, procs))
    res.append(Entry("jetbrains", msg("JetBrains IDE 快取與索引", "JetBrains IDE caches and indexes"), os.path.join(cache, "JetBrains"), "B",
                     msg("在 IDE 用 File > Invalidate Caches，或 Help > Delete Leftover IDE Directories；裡面可能有本機歷程（Local History），不要直接刪",
                         "use File > Invalidate Caches or Help > Delete Leftover IDE Directories in the IDE; it may hold Local History, so do not delete it directly"), action=MANUAL))
    res.append(Entry("playwright", msg("Playwright 瀏覽器", "Playwright browsers"), env_path("PLAYWRIGHT_BROWSERS_PATH") or os.path.join(cache, "ms-playwright"), "B",
                     "npx playwright uninstall", action=MANUAL))
    if IS_MAC:
        dev = os.path.join(home, "Library/Developer")
        res += [
            Entry("xcode-deriveddata", "Xcode DerivedData", os.path.join(dev, "Xcode/DerivedData"), "A",
                  msg("關閉 Xcode 後用 clear-folder；下次建置會比較久", "close Xcode, then use clear-folder; the next build takes longer"), ["Xcode", "xcodebuild"]),
            Entry("xcode-archives", "Xcode Archives", os.path.join(dev, "Xcode/Archives"), "B",
                  msg("在 Xcode 的 Window > Organizer 刪除不需要的封存；已上架版本的封存含 dSYM，刪掉就無法解析當機紀錄",
                      "delete unneeded archives in Xcode > Window > Organizer; archives of released versions hold the dSYMs needed to read crash logs"), action=MANUAL),
            Entry("xcode-devicesupport", "Xcode iOS DeviceSupport", os.path.join(dev, "Xcode/iOS DeviceSupport"), "B",
                  msg("確認不再偵錯那些 iOS 版本後，個別資料夾可用 trash；接上裝置時會重新產生", "individual folders can go to the Trash once those iOS versions are no longer debugged; regenerated when a device is connected"), action=MANUAL),
            Entry("simulators", msg("iOS 模擬器裝置", "iOS simulator devices"), os.path.join(dev, "CoreSimulator/Devices"), "B",
                  msg("xcrun simctl delete unavailable（刪掉已無法使用的模擬器），或在 Xcode 的 Devices and Simulators 個別刪除；裡面有測試資料",
                      "xcrun simctl delete unavailable (removes simulators that can no longer run), or delete them one by one in Xcode; they hold test data"), action=MANUAL),
            Entry("simulator-caches", msg("iOS 模擬器快取", "iOS simulator caches"), os.path.join(dev, "CoreSimulator/Caches"), "B",
                  msg("關閉 Xcode 與模擬器後由使用者自己處理", "let the user handle it after closing Xcode and Simulator"), action=MANUAL),
            Entry("user-logs", msg("使用者紀錄檔", "User logs"), os.path.join(home, "Library/Logs"), "A",
                  msg("用 clean-old-files 刪除舊紀錄；正在排查當機時先保留", "use clean-old-files for old logs; keep them while investigating a crash"), action=OLD_FILES),
        ]
        tmp = env_path("TMPDIR")
        if tmp:
            res.append(Entry("temp", msg("使用者暫存資料夾（TMPDIR）", "User temp folder (TMPDIR)"), tmp, "A",
                             msg("用 clean-old-files 刪除超過 7 天沒變動的檔案；macOS 也會自動清理", "use clean-old-files for files unchanged for 7 days; macOS also cleans it"), action=OLD_FILES))
    return res


def leftovers(ctx: Ctx, known: list[str]) -> list[Entry]:
    """~/.cache、~/Library/Caches 等位置裡，沒有列在上面的其他程式快取。每個程式一項。"""
    home, res = ctx.home, []
    how = msg("關閉那個程式後用 clear-folder；少數程式會在快取裡放離線內容，先確認", "close that app, then use clear-folder; a few apps keep offline content in their cache, so check first")
    roots = [env_path("XDG_CACHE_HOME") or os.path.join(home, ".cache")]
    if IS_MAC:
        roots.append(os.path.join(home, "Library/Caches"))
    else:
        for base, tail in ((".var/app", "cache"), ("snap", "common/.cache")):
            real = ctx.real(os.path.join(home, base))
            for n in _names(real):
                res.append(Entry(f"other:{base}/{n}", msg(f"{n} 的快取", f"{n} cache"), os.path.join(home, base, n, tail), "B", how, [n.split(".")[-1]]))
    for r in roots:
        real = ctx.real(r)
        for n in _names(real):
            p = os.path.join(r, n)
            if any(k == p or k.startswith(p + "/") for k in known):
                continue
            res.append(Entry(f"other:{os.path.relpath(r, home)}/{n}", msg(f"{n} 的快取", f"{n} cache"), p, "B", how))
    return [e for e in res if e.path not in known]


def _names(real: str | None) -> list[str]:
    if not real:
        return []
    try:
        with os.scandir(real) as it:
            return sorted(e.name for e in it if e.is_dir(follow_symlinks=False))
    except OSError:
        return []
