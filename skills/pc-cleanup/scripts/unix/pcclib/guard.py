"""清理前的安全檢查：哪些位置能清、哪些不能、為什麼。

兩層都要通過，而且每次做兩遍（試跑時一次、真的要動之前再一次）：
1. 白名單：只接受認得的位置。
   - 永久刪除（clear-folder、clean-old-files）：allowlist.py 裡逐項查證過可以重建的快取，以及系統暫存。
     放在 ~/.cache 或 ~/Library/Caches 底下不代表可以重建，不在名單裡就不接受。
   - trash（可以還原）：上面這些、快取位置裡其他程式的資料夾、認得出的開發產物（artifacts.py），
     以及下載、桌面、文件、圖片、音樂、影片「裡面」的項目。
2. 黑名單：就算落在白名單裡，系統、家目錄本身、同步資料夾、機密、瀏覽器設定檔、放了不可重建資料的快取等仍然拒絕。
   往裡面找到這些東西時也拒絕；沒有找完（時間到、讀不到）就當成無法確認，一樣拒絕。

Flatpak、snap 與 macOS 沙盒裡的位置會換算成標準位置（~/.cache/…），套用同一份名單與拒絕規則。

檢查的對象依序是：使用者給的字串、解析連結後的實際位置、經由其他掛載點的別名；環境變數（XDG_CONFIG_HOME 等）或連結把資料夾
搬到別處時，換算回標準位置再查一次；最後用裝置與 inode 編號比對受保護的資料夾，擋下大小寫、Unicode、firmlink 造成的別名。

拒絕規則比對名稱時一律不分大小寫與 Unicode 組合方式，在大小寫有別的 Linux 上會多擋一些，這是刻意的。
永久刪除的名單相反，不分大小寫會多放行：Linux 上要大小寫完全相同才算在名單裡（allowlist.exact），macOS 維持不分。
"""
from __future__ import annotations

import os
import pwd
import re
import stat
import time
from dataclasses import dataclass, field
from fnmatch import fnmatchcase

from .allowlist import ALWAYS_REBUILT, NOT_REBUILDABLE, covers, exact, lookup, rest_below
from .artifacts import match, rules
from .common import IS_MAC, PccError, env_path, home_dir, norm, printable
from .fsutil import MountTable, ResolveError, WalkStats, fold, is_under, resolve_local, walk
from .i18n import msg
from .runcmd import Runner

CLEAR, OLD, TRASH = "clear", "old", "trash"
CHECK_SECONDS = 60   # 往裡面找不能動的東西最多花多久；沒找完就拒絕

# ---- 拒絕規則與 trash 的位置（全部用 fold 後的小寫比對） ----

# 根目錄底下的系統資料夾：本身與底下都不能動（/lib、/lib64 等用開頭比對）
SYSTEM_TOP = {"usr", "etc", "bin", "sbin", "boot", "opt", "var", "sys", "proc", "dev", "run", "root", "srv", "snap", "nix", "gnu", "init",
              "lost+found", "system", "library", "applications", "network", "cores", "private", "efi", "ostree", "sysroot"}
# 只擋本身：底下是各使用者、各磁碟或暫存
TOP_SELF_ONLY = {"home", "users", "mnt", "media", "volumes", "tmp"}

# 個人資料夾：本身不能動，裡面的東西不能永久刪除。trash 只處理 PERSONAL_ITEMS 這幾個「裡面」的項目
PERSONAL_ITEMS = {"documents", "desktop", "downloads", "pictures", "movies", "music", "videos",
                  "文件", "桌面", "下載", "圖片", "影片", "音樂", "视频", "图片", "音乐", "下载", "文档"}
PERSONAL = PERSONAL_ITEMS | {"public", "templates", "公共", "範本", "模板"}
_PERSONAL_XDG = ("DESKTOP", "DOWNLOAD", "DOCUMENTS", "MUSIC", "PICTURES", "VIDEOS")

# 雲端同步資料夾：在這裡移走檔案，雲端與其他裝置上的也會一起消失，所以本身與底下對三種用途都拒絕
_CLOUD = re.compile(r"(?:dropbox|one ?drive|google ?drive|my drive|nextcloud|owncloud|proton ?drive|icloud ?drive|pcloud ?drive|megasync|box sync|"
                    r"creative cloud(?: files)?|synology ?drive|syncthing|seafile)(?:[ (\d].*)?$")
# 家目錄或個人資料夾的第一層另外擋這些（名稱太普通，放在別的地方不一定是同步資料夾）與任何以同步服務開頭的名稱
_CLOUD_TOP = {"box", "sync", "mega"}
_CLOUD_PREFIX = ("dropbox", "onedrive", "google drive", "googledrive", "nextcloud", "owncloud", "creative cloud", "synologydrive")
SYNCED = [("library", "mobile documents"), ("library", "cloudstorage")]
# 同步程式在它的資料夾裡留下的檔案：使用者把同步資料夾改了名稱或放在「文件」裡時，靠這些認出來
_SYNC_MARKS = {".stfolder", ".dropbox.cache", ".owncloudsync.log", ".nextcloudsync.log", ".tmp.drivedownload", ".tmp.driveupload", ".synologyworkingdirectory"}
_SYNC_DB = re.compile(r"\._?sync_[0-9a-f]+\.db$")

# 機密、身分與不能重建的程式資料：本身與底下都不能動
SECRET = [(".ssh",), (".gnupg",), (".pki",), (".aws",), (".azure",), (".kube",), (".docker",), (".password-store",), (".netrc",), (".npmrc",),
          (".pypirc",), (".git-credentials",), (".gitconfig",), (".config", "gcloud"), (".config", "gh"), (".config", "op"), (".config", "sops"),
          (".local", "share", "keyrings"), (".local", "share", "kwalletd"), (".cache", "keyring"), (".claude",), (".claude.json",), (".codex",),
          ("library", "keychains"), ("library", "mail"), ("library", "messages"), ("library", "calendars"), ("library", "reminders"),
          ("library", "contacts"), ("library", "accounts"), ("library", "cookies"), ("library", "passes"), ("library", "health"),
          ("library", "photos"), ("library", "safari"), ("library", "preferences"), ("library", "identityservices"),
          ("library", "application support", "mobilesync"), ("library", "application support", "addressbook"),
          ("library", "application support", "com.apple.tcc"), ("library", "application support", "callhistorydb")]

# 整層不能清、也不能丟垃圾桶；只能處理底下某個程式的資料夾
WHOLE_ONLY = [(".config",), (".local",), (".local", "bin"), (".local", "share"), (".local", "state"), (".local", "lib"), (".cache",), (".cache", "google"), ("library", "caches", "google"), (".var",),
              (".config", "mozilla"), (".config", "mozilla", "firefox"), (".local", "share", "mozilla"),
              (".var", "app"), ("snap",), (".mozilla",), (".mozilla", "firefox"), ("library",), ("library", "caches"),
              ("library", "application support"), ("library", "containers"), ("library", "group containers"), ("library", "developer"),
              ("library", "developer", "xcode"), ("library", "developer", "coresimulator"), ("library", "launchagents"), ("library", "fonts"),
              ("library", "services"), ("library", "logs")]

# 瀏覽器的使用者資料根目錄：書籤、密碼、登入狀態都在裡面，只有固定名稱的快取資料夾可以處理
BROWSER_ROOTS = [(".config", n) for n in ("google-chrome", "google-chrome-beta", "google-chrome-unstable", "chromium", "microsoft-edge",
                                          "microsoft-edge-beta", "microsoft-edge-dev", "vivaldi", "opera", "bravesoftware")]
BROWSER_ROOTS += [("library", "application support", *n) for n in (
    ("google",), ("chromium",), ("microsoft edge",), ("bravesoftware",), ("vivaldi",), ("com.operasoftware.opera",), ("arc",), ("firefox",),
    ("librewolf",), ("orion",), ("zen",), ("thunderbird",))]
# Firefox 147 起，新安裝的設定檔可能在 ~/.config/mozilla/firefox
BROWSER_ROOTS += [(".config", "mozilla"), (".mozilla", "firefox"), (".librewolf",), (".thunderbird",), (".zen",), ("snap", "firefox"), ("snap", "chromium"), ("snap", "thunderbird")]

# 由工具自己管理、直接刪檔會壞掉或官方要求用指令清的位置：三種用途都不接受，改用官方指令
TOOL_MANAGED = [
    ((".cache", "uv"), "uv cache clean"), ((".npm",), "npm cache clean --force"), ((".cargo",), "https://doc.rust-lang.org/cargo/guide/cargo-home.html#clearing-the-cache"),
    ((".rustup",), "rustup toolchain uninstall"), ((".gradle",), "gradle --stop"), ((".m2",), "mvn dependency:purge-local-repository"),
    (("go", "pkg"), "go clean -modcache"), ((".local", "share", "pnpm"), "pnpm store prune"), (("library", "pnpm"), "pnpm store prune"),
    ((".local", "share", "containers"), "podman system prune"), (("library", "containers", "com.docker.docker"), "docker system prune"),
    (("library", "developer", "coresimulator"), "xcrun simctl delete unavailable"), (("library", "developer", "xcode", "archives"), "Xcode > Window > Organizer"),
    ((".local", "share", "flatpak"), "flatpak uninstall --unused"), ((".ollama",), "ollama rm <model>"), ((".conda",), "conda clean --all"),
    ((".cache", "pre-commit"), "pre-commit clean"), ((".cache", "bazel"), "bazel clean --expunge"), (("library", "caches", "bazel"), "bazel clean --expunge"),
    ((".cache", "pypoetry"), "poetry cache clear --all <name>"), (("library", "caches", "pypoetry"), "poetry cache clear --all <name>"),  # 專案的 venv 也在裡面
]

# ~/Library/Caches 裡由 macOS 自己管理、名稱不是 com.apple. 開頭的資料夾
APPLE_CACHES = {"cloudkit", "familycircle", "familycircled", "geoservices", "passkit", "gamekit", "askpermissiond", "metadata", "temporaryitems"}

# 程式的設定資料夾裡，trash 可以處理的 Chromium／Electron 快取名稱（永久刪除看 allowlist.py）。「Cache」太普通，只有認得的程式才算
_CHROMIUM_CACHES = {"code cache", "gpucache", "shadercache", "grshadercache", "graphitedawncache", "dawncache", "dawngraphitecache", "dawnwebgpucache",
                    "cacheddata", "cachedextensionvsixs"}
_CHROMIUM_APPS = {"google-chrome", "google-chrome-beta", "google-chrome-unstable", "chromium", "microsoft-edge", "microsoft-edge-beta", "microsoft-edge-dev",
                  "vivaldi", "opera", "bravesoftware", "google", "microsoft edge", "arc", "com.operasoftware.opera", "code", "code - insiders", "vscodium",
                  "cursor", "windsurf", "slack", "discord", "claude"}
# 程式資料夾與快取之間可以出現的層級：產品名稱與使用者設定檔
_PROFILE = re.compile(r"(?:default|guest profile|system profile|profile \d+|partitions|chrome(?: beta| canary)?|brave-browser(?:-beta|-nightly)?|user data)$")

# 環境變數把資料夾搬到別處時，對應的標準位置（黑名單照標準位置的規則查）
ENV_ALIASES = [("XDG_CONFIG_HOME", (".config",)), ("XDG_DATA_HOME", (".local", "share")), ("XDG_STATE_HOME", (".local", "state")), ("XDG_CACHE_HOME", (".cache",)),
               ("HF_HOME", (".cache", "huggingface")), ("RCLONE_CACHE_DIR", (".cache", "rclone")), ("GNUPGHOME", (".gnupg",)), ("PASSWORD_STORE_DIR", (".password-store",)),
               ("DOCKER_CONFIG", (".docker",)), ("CLAUDE_CONFIG_DIR", (".claude",)), ("CODEX_HOME", (".codex",)), ("CARGO_HOME", (".cargo",)), ("RUSTUP_HOME", (".rustup",)),
               ("GRADLE_USER_HOME", (".gradle",))]
# 這些資料夾如果是連到別處的符號連結，實際位置照同樣的規則查
LINKED = (".config", ".local", ".local/share", ".local/state", ".cache", ".var", ".mozilla", "snap", "Library", "Library/Caches", "Library/Application Support",
          "Library/Developer", "Library/Developer/Xcode/DerivedData")

# 任何地方出現都拒絕的名稱
_SECRET_ANYWHERE = {".ssh", ".gnupg", ".password-store", "keychains", "keyrings"}
# 瀏覽器設定檔的特徵：書籤、密碼與登入狀態就在旁邊。放在任何地方（包括快取與暫存）都不能動
PROFILE_MARKS = {"local state", "login data", "key4.db", "logins.json"}
# 看起來是一個檔案、其實是整個圖庫或專案的套件：不能從裡面拿走東西，整個移走也會影響同步
_BUNDLES = (".photoslibrary", ".migratedphotolibrary", ".musiclibrary", ".tvlibrary", ".imovielibrary", ".fcpbundle", ".aplibrary", ".lrlibrary")
# 家目錄第一層以 . 開頭、但放的是使用者專案環境的資料夾
DOT_PROJECTS = {".virtualenvs", ".venvs", ".worktrees"}


@dataclass
class Target:
    raw: str
    path: str                 # 實際位置（trash：上層已解析，最後一層保持原樣）
    ident: tuple[int, int]    # （裝置, inode）
    is_dir: bool
    is_link: bool
    fs_dev: int
    git_repos: list = field(default_factory=list)
    notes: list = field(default_factory=list)   # 不拒絕、但要告訴使用者的事


def _parts(path: str, key=fold) -> tuple[str, ...]:
    p = tuple(key(x) for x in path.split("/") if x)
    # macOS：/System/Volumes/Data/Users 就是 /Users；/private/var 就是 /var
    if p[:3] == ("system", "volumes", "data"):
        p = p[3:]
    if len(p) > 1 and p[0] == "private" and p[1] in ("var", "tmp", "etc"):
        p = p[1:]
    return p


def cloud_name(name: str, top: bool) -> bool:
    return bool(_CLOUD.match(name)) or (top and (name in _CLOUD_TOP or name.startswith(_CLOUD_PREFIX)))


def is_sync_mark(name: str) -> bool:
    f = fold(name)
    return f in _SYNC_MARKS or bool(_SYNC_DB.match(f))


def _under(p: tuple, base: tuple) -> bool:
    return p[:len(base)] == base


def _standard(r: tuple) -> tuple:
    """Flatpak、snap、macOS 沙盒裡的位置換算成標準位置，例如 .var/app/<id>/cache/x -> .cache/x。不是這些位置時是空的。"""
    if r[:2] == (".var", "app") and len(r) > 3:
        base = {"cache": (".cache",), "config": (".config",), "data": (".local", "share")}.get(r[3])
        return base + r[4:] if base else r[3:]
    if r[0] == "snap" and len(r) > 3:
        return r[3:]
    # 名單在 Linux 用原本的大小寫比對，所以兩種寫法都要認得
    if r[:2] in (("library", "containers"), ("Library", "Containers")) and r[3:4] in (("data",), ("Data",)):
        return r[4:]
    return r[3:] if r[:2] in (("library", "group containers"), ("Library", "Group Containers")) else ()


def _cache_area(r: tuple) -> bool:
    """r（標準位置）是不是在放快取的地方。只代表 trash 可以處理，不代表可以重建；能不能永久刪除看 Guard.is_known。"""
    if r[:1] == (".cache",):
        return len(r) > 1
    if r[:2] in (("library", "caches"), ("library", "logs")):
        return len(r) > 2
    if r[:1] == (".config",):
        return _app_cache(r[1:])
    if r[:2] == ("library", "application support"):
        return _app_cache(r[2:])
    return False


def _app_cache(r: tuple) -> bool:
    """r：設定資料夾（~/.config、~/Library/Application Support）底下，從程式名稱開始的路徑。"""
    for i, x in enumerate(r[1:], 1):
        if x in _CHROMIUM_CACHES or (x == "cache" and r[0] in _CHROMIUM_APPS):
            return all(_PROFILE.match(m) or (n and r[n] == "partitions") for n, m in enumerate(r[1:i]))
    return False


def _user_dirs(home: str) -> list[tuple[tuple[str, ...], bool]]:
    """~/.config/user-dirs.dirs 裡的個人資料夾（名稱可能是「文件」「下載」等）：（路徑, trash 能不能處理裡面的項目）。"""
    res = []
    try:
        cfg = os.path.join(home, ".config", "user-dirs.dirs")
        with open(cfg, encoding="utf-8", errors="surrogateescape") as f:
            for line in f.read(65536).split("\n"):
                m = re.match(r'^\s*XDG_([A-Z]+)_DIR="(.*)"\s*$', line)
                if m:
                    p = m.group(2).replace("$HOME", home)
                    # 設定成家目錄本身表示「沒有這個資料夾」
                    if p.startswith("/") and norm(p) != home:
                        res.append((_parts(norm(p)), m.group(1) in _PERSONAL_XDG))
    except OSError:
        pass
    return res


class Guard:
    def __init__(self, mounts: MountTable, session: str | None = None):
        self.mounts = mounts
        self.uid = os.geteuid()
        self.homes: list[str] = []
        candidates = [home_dir()]
        try:
            # HOME 被改過時，帳號資料裡真正的家目錄一樣要保護
            candidates.append(norm(pwd.getpwuid(self.uid).pw_dir))
        except KeyError:
            pass
        for h in candidates:
            forms = [h]
            try:
                forms.append(resolve_local(h, mounts))
            except (ResolveError, KeyError):
                pass
            for f in forms:
                if f.strip("/") and f not in self.homes:
                    self.homes.append(f)
        self.home_parts = [_parts(h) for h in self.homes]
        self.exact_homes = [_parts(h, exact) for h in self.homes]
        self.exact_aliases: list[tuple[tuple, tuple]] = []   # 可以當成白名單的 aliases，比對鍵是 exact
        self.extra_personal = [p for h in self.homes for p in _user_dirs(h)]
        self.sessions = [_parts(s) for s in ([session, os.path.realpath(session)] if session else [])]
        self.aliases = self._find_aliases()
        self._idents: tuple | None = None
        self._icloud: bool | None = None

    def _find_aliases(self) -> list[tuple[tuple, tuple, bool]]:
        """（實際位置, 標準位置, 能不能當成白名單）。

        搬到別處的快取資料夾，自己的名稱裡要有 cache 才當成白名單：XDG_CACHE_HOME 指到一般資料夾、~/.cache 連到整顆資料碟時，
        裡面的東西不能都當成快取。黑名單不受這個限制。
        """
        found = [(env_path(k), canon) for k, canon in ENV_ALIASES]
        for h in self.homes:
            found += [(os.path.join(h, *rel.split("/")), tuple(rel.split("/"))) for rel in LINKED]
        res = []
        for path, name in found:
            if not path:
                continue
            canon = tuple(map(fold, name))
            forms = [path]
            try:
                forms.append(resolve_local(path, self.mounts))
            except (ResolveError, KeyError):
                pass
            for form in forms:
                p = _parts(form)
                own = any(p == hp + canon for hp in self.home_parts)
                if not p or own or any(hp[:len(p)] == p for hp in self.home_parts) or any(p == a[0] and canon == a[1] for a in res):
                    continue
                trusted = "cache" in p[-1] or p[-1] == "deriveddata"
                res.append((p, canon, trusted))
                if trusted:
                    self.exact_aliases.append((_parts(form, exact), tuple(map(exact, name))))
        return res

    def _forms(self, p: tuple) -> list[tuple[tuple, bool]]:
        """這個位置換算成家目錄底下的標準位置：（相對路徑, 能不能當成白名單）。不在家目錄、也不是搬走的資料夾時是空的。

        Flatpak、snap、沙盒裡的位置會有兩個：原本的，以及換算後的。拒絕規則兩個都要通過。
        """
        homes = [hp for hp in self.home_parts if _under(p, hp)]
        res = [(p[len(max(homes, key=len)):], True)] if homes else []
        res += [(canon + p[len(base):], trusted) for base, canon, trusted in self.aliases if _under(p, base)]
        return res + [(std, trusted) for std, trusted in ((_standard(r), t) for r, t in res) if std]

    # ---- 1. 字串規則 ----

    @staticmethod
    def lexical(raw: str) -> str:
        """檢查形式並回傳去掉多餘斜線的路徑；不碰檔案系統。"""
        if not raw or "\0" in raw:
            raise PccError(msg("路徑是空的或含有不合法的字元", "The path is empty or contains invalid characters"))
        if raw.startswith("~"):
            raise PccError(msg(f"請給完整路徑，不要用 ~：{raw}", f"Give the full path instead of ~: {raw}"))
        if not raw.startswith("/"):
            raise PccError(msg(f"只接受 / 開頭的完整路徑：{raw}", f"Only absolute paths starting with / are accepted: {raw}"))
        parts = [p for p in raw.split("/") if p and p != "."]
        if ".." in parts:
            raise PccError(msg(f"路徑不能含有 ..：{raw}", f"The path must not contain ..: {raw}"))
        return "/" + "/".join(parts)

    def rule_reason(self, path: str, purpose: str, leaf: bool = True) -> str | None:
        """只看字串的規則。回傳拒絕的原因；可以時回傳 None。

        leaf=False：最後一層的名稱先不當成同步資料夾，等確定它是資料夾再查（下載的 OneDrive.pkg 不是同步資料夾）。
        """
        p = _parts(path)
        if not p:
            return msg("檔案系統的根目錄", "the root of the file system")
        for hp in self.home_parts:
            if hp[:len(p)] == p:
                return msg("家目錄本身或它的上層", "the home folder itself or one of its parents")
        for sp in self.sessions:
            if p[:len(sp)] == sp or sp[:len(p)] == p:
                return msg("這次清理的工作階段資料夾（紀錄在裡面）或它的上層", "this cleanup's session folder (it holds the logs) or one of its parents")
        why = self._cloud_reason(p, leaf)
        if why:
            return why
        for base, _canon, _t in self.aliases:
            if len(p) < len(base) and _under(base, p):
                return msg("程式資料資料夾的上層", "a parent of an app data folder")
        for ep, _items in self.extra_personal:
            if p == ep or _under(ep, p) or (purpose != TRASH and _under(p, ep)):
                return self._personal(purpose)
        if any(x in _SECRET_ANYWHERE for x in p):
            return self._secret()
        if any(x.endswith(_BUNDLES) for x in p):
            return msg("照片、音樂或影片程式的資料庫", "a photo, music or video app's library")
        forms = self._forms(p)
        if not any(_under(p, hp) for hp in self.home_parts):
            why = self._system_reason(p, purpose)
        return why or next(filter(None, (self._home_reason(r, purpose) for r, _t in forms)), None)

    def _cloud_reason(self, p: tuple, leaf: bool = True) -> str | None:
        """路徑中任何一層是同步資料夾就拒絕。"""
        homes = [hp for hp in self.home_parts if _under(p, hp)]
        r = p[len(max(homes, key=len)):] if homes else p
        hit = any(_under(r, e) for e in SYNCED) if homes else False
        if not hit and not (homes and (r[0].startswith(".") or r[0] in ("library", "snap"))):
            hit = any(cloud_name(x, bool(homes) and (i == 0 or (i == 1 and r[0] in PERSONAL))) for i, x in enumerate(r if leaf else r[:-1]))
        return self._cloud() if hit else None

    @staticmethod
    def _cloud() -> str:
        return msg("雲端同步資料夾，移走或刪除會同時影響雲端與其他裝置上的檔案；請使用者自己在同步程式或網頁上處理",
                   "a cloud sync folder; moving or deleting items also removes them from the cloud and other devices. The user should do it in the sync app or on its website")

    @staticmethod
    def _personal(purpose: str) -> str:
        if purpose == TRASH:
            return msg("整個個人資料夾；只能處理裡面的個別項目", "a whole personal folder; only individual items inside it can be handled")
        return msg("個人資料夾，裡面的檔案刪了無法重建；需要清理時改用 trash 丟垃圾桶", "a personal folder whose files cannot be rebuilt; use trash instead")

    def _system_reason(self, p: tuple, purpose: str) -> str | None:
        sysmsg = msg("系統資料夾", "a system folder")
        # 暫存位置的例外：/var/tmp/<項目>、macOS 的 /var/folders/xx/yyy/T
        if p[:2] == ("var", "tmp"):
            return sysmsg if len(p) == 2 else self._temp_reason(p[2:], purpose)
        if p[:2] == ("var", "folders"):
            if len(p) >= 5 and p[4] == "t":
                if len(p) == 5:
                    return None if purpose == OLD else msg("整個使用者暫存資料夾；只能用 clean-old-files 清舊檔", "the whole user temp folder; only clean-old-files may be used on it")
                return self._temp_reason(p[5:], purpose)
            return sysmsg
        if p[0] in SYSTEM_TOP or p[0].startswith("lib"):
            return sysmsg
        if len(p) == 1 and p[0] in TOP_SELF_ONLY:
            return sysmsg
        if p[0] == "tmp":
            return self._temp_reason(p[1:], purpose)
        if p[0] in ("home", "users") and len(p) == 2:
            return msg("其他使用者的家目錄", "another user's home folder")
        return None

    @staticmethod
    def _temp_reason(rel: tuple, purpose: str) -> str | None:
        # Claude Code 的暫存：/tmp/claude-<uid>/<專案>/<session>，其他 session 可能正在執行
        if (rel[0] == "claude" or rel[0].startswith("claude-")) and len(rel) < 3:
            return msg("AI 工具所有工作階段共用的暫存；只能處理單一已結束的 session 資料夾", "temp space shared by all AI tool sessions; only a single finished session folder can be handled")
        if rel[0].startswith((".x11", ".ice", ".xim", ".font", "systemd-private", "ssh-", "tmux-", "snap-private")):
            return msg("系統或正在執行的程式使用的暫存", "temp space used by the system or running programs")
        return None

    @staticmethod
    def _secret() -> str:
        return msg("金鑰、密碼、帳號或無法重建的程式資料", "keys, passwords, accounts or app data that cannot be rebuilt")

    def _home_reason(self, r: tuple, purpose: str) -> str | None:
        """r：家目錄底下的相對路徑（至少一層）。"""
        def under(entry: tuple) -> bool:
            return r[:len(entry)] == entry

        if r[0] in PERSONAL and (purpose != TRASH or len(r) == 1):
            return self._personal(purpose)
        if r in WHOLE_ONLY:
            return msg("整個設定或程式資料資料夾；只能處理底下某個程式的資料夾", "a whole settings or app data folder; only a single program's folder inside it can be handled")
        for e in SECRET:
            if under(e) or e[:len(r)] == r:
                return self._secret()
        if r[0] == ".cache" and len(r) > 1 and r[1].startswith("keyring"):
            return self._secret()
        if r[0] == "pccleanup":
            return msg("清理工作階段的紀錄資料夾，裡面有還原需要的紀錄", "the cleanup session folder, which holds the logs needed to undo changes")
        if under((".trash",)) or under((".local", "share", "trash")):
            return msg("垃圾桶；清空垃圾桶是永久刪除，請使用者自己在檔案管理員操作", "the Trash; emptying it is permanent and should be done by the user in the file manager")
        # HF_HOME 本身含登入用的 token
        if r == (".cache", "huggingface") or (r[:2] == (".cache", "huggingface") and r[2] not in ("hub", "xet", "assets")):
            return msg("裡面有 Hugging Face 的登入 token 或自己錄製的資料集（lerobot）；只能處理底下的 hub、xet、assets",
                       "it holds the Hugging Face login token or datasets recorded locally (lerobot); only hub, xet or assets inside it can be handled")
        for e, why in NOT_REBUILDABLE:
            if covers(e, r):
                return why()
        if r[:2] == ("library", "caches") and (r[2].startswith("com.apple.") or r[2] in APPLE_CACHES):
            return msg("macOS 自己管理的快取", "a cache managed by macOS itself")
        area = _cache_area(_standard(r) or r)
        if (r[:2] == (".var", "app") or r[0] == "snap") and not area:
            return msg("Flatpak 或 snap 程式的資料；請用 flatpak uninstall --delete-data 或 snap remove", "data of a Flatpak or snap app; use flatpak uninstall --delete-data or snap remove")
        if r[0] == "library" and len(r) == 2:
            return msg("系統管理的 ~/Library 資料夾", "a ~/Library folder managed by the system")
        if len(r) >= 3 and r[:2] in (("library", "containers"), ("library", "group containers"), ("library", "application support")) and "com.apple." in r[2]:
            return msg("macOS 內建程式的資料", "data of a built-in macOS app")
        for b in BROWSER_ROOTS:
            if under(b) and not area:
                return msg("瀏覽器或郵件程式的設定檔（書籤、密碼、登入狀態）；只能處理裡面的快取資料夾",
                           "a browser or mail profile (bookmarks, passwords, sign-ins); only cache folders inside it can be handled")
        for e, cmd in TOOL_MANAGED:
            if under(e):
                return msg(f"由工具自己管理，請用官方做法：{cmd}", f"managed by its own tool; use the official method: {cmd}")
        return None

    # ---- 2. 白名單 ----

    @staticmethod
    def _any_name(path: str) -> bool:
        return any(x in ALWAYS_REBUILT for x in _parts(path, exact))

    def _is_temp(self, p: tuple) -> bool:
        return not any(_under(p, hp) for hp in self.home_parts) and (p[0] == "tmp" or p[:2] in (("var", "tmp"), ("var", "folders")))

    def _listed(self, path: str) -> bool:
        """在 allowlist.KNOWN 裡。換算方式和 _forms 相同，但名稱用 exact 比對。"""
        p = _parts(path, exact)
        homes = [hp for hp in self.exact_homes if _under(p, hp)]
        res = [p[len(max(homes, key=len)):]] if homes else []
        res += [canon + p[len(base):] for base, canon in self.exact_aliases if _under(p, base)]
        return any(lookup(r) or lookup(_standard(r)) for r in res if r)

    def is_known(self, path: str) -> bool:
        """在可以永久刪除的名單裡，或是系統暫存。"""
        return self._any_name(path) or self._is_temp(_parts(path)) or self._listed(path)

    def is_cache(self, path: str) -> bool:
        """在放快取或暫存的地方（不一定認得、不一定能重建）。"""
        p = _parts(path)
        return self.is_known(path) or any(trusted and _cache_area(r) for r, trusted in self._forms(p))

    def clear_reason(self, path: str) -> str | None:
        """永久刪除的條件：在名單裡（或系統暫存），而且上層不是 git 專案。"""
        if not self.is_known(path):
            if self.is_cache(path):
                return msg("不認得這個快取，不能確定可以重建，所以不永久刪除。請使用者確認是哪個程式的；確定不需要時可以用 trash 移到垃圾桶",
                           "not in the list of known caches, so it may not be rebuildable and is not deleted permanently. The user should check which app it belongs to; if it is not needed, use trash")
            return msg("不在已知的快取或暫存位置，不能永久刪除；專案的產物或個人檔案改用 trash，其他請使用者自己處理",
                       "not in a known cache or temp location, so it cannot be deleted permanently; use trash for project artifacts or personal files, and let the user handle anything else")
        if not self._any_name(path):
            q = os.path.dirname(path)
            while True:
                if is_git_repo(q):
                    return msg(f"在 git 專案裡（{q}），可能是有版本管理的檔案", f"inside a git repository ({q}); it may be a tracked file")
                if q == "/":
                    break
                q = os.path.dirname(q)
        return None

    def trash_reason(self, path: str, is_dir: bool) -> str | None:
        """trash 的條件：放快取的地方與暫存、認得出的開發產物，或個人資料夾裡面的項目。"""
        if self.is_cache(path):
            return None
        tops = [r[0] for r, _t in self._forms(_parts(path))]
        if any(t in ("library", "snap") or (t.startswith(".") and t not in DOT_PROJECTS) for t in tops):
            return msg("程式的設定或資料，移走可能讓程式壞掉或遺失資料。trash 在這裡只處理快取；請使用者從那個程式裡清除、解除安裝它，或自己在檔案管理員處理",
                       "app settings or data; moving it may break the app or lose data. Here trash only handles caches. The user should clear it in that app, uninstall the app, or use the file manager")
        if self._in_personal(path) or (is_dir and _is_artifact(path)):
            return None
        return msg("trash 只處理三種項目：快取與暫存、認得出的開發產物（node_modules、target、venv 等），以及下載、桌面、文件、圖片、音樂、影片資料夾裡面的項目。"
                   "這個位置不屬於這三種；確定不需要時，請使用者自己在檔案管理員刪除",
                   "trash handles only caches and temp files, recognized dev artifacts (node_modules, target, venv...), and items inside the Downloads, Desktop, Documents, "
                   "Pictures, Music and Movies/Videos folders. This is none of those; if it is not needed, the user should delete it in the file manager")

    def _in_personal(self, path: str) -> bool:
        p = _parts(path)
        for r, _t in self._forms(p):
            if r[0] in PERSONAL_ITEMS and len(r) > 1:
                return True
        if any(items and len(p) > len(ep) and _under(p, ep) for ep, items in self.extra_personal):
            return True
        # ~/Downloads 是連到別處的連結時，實際位置要用編號比對
        personal = self._protected_idents()[1]
        q = os.path.dirname(path)
        while q != "/":
            try:
                st = os.lstat(q)
            except OSError:
                return False
            hit = personal.get((st.st_dev, st.st_ino))
            if hit:
                return fold(os.path.basename(hit)) in PERSONAL_ITEMS
            q = os.path.dirname(q)
        return False

    def misplaced(self, path: str) -> str | None:
        """工具的快取設定成家目錄、個人資料夾或同步資料夾時，說明原因；一般位置回傳 None。"""
        p = _parts(path)
        if not p or any(_under(hp, p) for hp in self.home_parts):
            return msg("家目錄本身或它的上層", "the home folder itself or one of its parents")
        if any(r[0] in PERSONAL for r, _t in self._forms(p)) or any(_under(p, ep) or _under(ep, p) for ep, _i in self.extra_personal):
            return msg("個人資料夾", "a personal folder")
        return self._cloud_reason(p)

    # ---- 3. inode 比對 ----

    def _protected_idents(self) -> tuple[dict, dict, dict]:
        """受保護資料夾的（裝置, inode）-> 路徑。self_only：只擋本身；personal：另外擋裡面的永久刪除；deep：本身與底下都擋。"""
        if self._idents is None:
            self_only, personal, deep = {}, {}, {}

            def add(d: dict, path: str) -> None:
                try:
                    if not self.mounts.find(path).local:
                        return
                    st = os.stat(path)
                    d.setdefault((st.st_dev, st.st_ino), path)
                except (OSError, KeyError):
                    pass

            for h in self.homes:
                q = h
                while q != "/":
                    add(self_only, q)
                    q = os.path.dirname(q)
                try:
                    names = os.listdir(h)
                except OSError:
                    names = []
                for n in names:
                    f = fold(n)
                    if cloud_name(f, True) or (f,) in SECRET:
                        add(deep, os.path.join(h, n))
                    elif f in PERSONAL:
                        add(personal, os.path.join(h, n))
                for n in ("Library/Mobile Documents", "Library/CloudStorage", "Library/Keychains", ".local/share/keyrings"):
                    add(deep, os.path.join(h, n))
                for n in LINKED:
                    if n != "Library/Developer/Xcode/DerivedData":
                        add(self_only, os.path.join(h, n))
            for n in ("/", "/usr", "/etc", "/bin", "/sbin", "/lib", "/boot", "/opt", "/var", "/System", "/Library", "/Applications", "/tmp", "/root"):
                add(self_only, n)
            self._idents = (self_only, personal, deep)
        return self._idents

    def _ident_reason(self, path: str, st: os.stat_result, purpose: str) -> str | None:
        me = (st.st_dev, st.st_ino)
        _self_only, personal, deep = self._protected_idents()
        for d in self._idents:
            if me in d:
                return msg(f"和受保護的資料夾是同一個位置：{d[me]}", f"it is the same location as a protected folder: {d[me]}")
        q = os.path.dirname(path)
        while True:
            try:
                qs = os.lstat(q)
            except OSError:
                return msg("上層資料夾無法檢查", "a parent folder could not be checked")
            key = (qs.st_dev, qs.st_ino)
            hit = deep.get(key) or (personal.get(key) if purpose != TRASH else None)
            if hit:
                return msg(f"在受保護的資料夾裡：{hit}", f"it is inside a protected folder: {hit}")
            if q == "/":
                return None
            q = os.path.dirname(q)

    def _sync_reason(self, path: str, is_dir: bool) -> str | None:
        """本身或任何一層上層有同步程式留下的檔案：使用者自己取名的同步資料夾。"""
        q = path if is_dir else os.path.dirname(path)
        while True:
            try:
                if any(is_sync_mark(n) for n in os.listdir(q)):
                    return self._cloud()
            except OSError:
                pass  # 只能通過、不能列舉的上層（別人的資料夾）
            if q == "/":
                return None
            q = os.path.dirname(q)

    def _icloud_desktop(self) -> bool:
        """macOS 的「桌面與文件」iCloud 同步是否看得出已開啟。

        Apple 沒有提供查詢的方法：這裡看 iCloud 雲碟裡有沒有對應的項目，以及 Finder 的設定值。兩個都沒有時不代表沒開，呼叫端要提醒使用者確認。
        """
        if self._icloud is None:
            cloud = [os.path.join(h, "Library/Mobile Documents/com~apple~CloudDocs", n) for h in self.homes for n in ("Desktop", "Documents")]
            self._icloud = any(os.path.lexists(p) for p in cloud) or \
                Runner(self.mounts).run(["/usr/bin/defaults", "read", "com.apple.finder", "FXICloudDriveDesktop"], timeout=10).out.strip() == "1"
        return self._icloud

    # ---- 4. 裡面與旁邊的內容 ----

    def _profile_reason(self, path: str, is_dir: bool) -> str | None:
        """本身是瀏覽器設定檔的檔案，或在瀏覽器設定檔裡面（快取與暫存位置才往上看）。裡面有沒有由 find_nested 檢查。"""
        if not is_dir and fold(os.path.basename(path)) in PROFILE_MARKS:
            return self._profile(path)
        p = _parts(path)
        if self._is_temp(p):
            stop = 1 if p[0] == "tmp" else 2 if p[1] == "tmp" else 5   # 暫存資料夾本身：裡面的散檔和這個項目無關
        else:
            listed = self._listed(path)
            areas = [r for r, _t in self._forms(p) if listed or _cache_area(r)]
            # 設定資料夾裡的固定快取名稱（例如 Default/Code Cache）旁邊本來就是設定檔
            if not areas or any(r[0] == ".config" or r[:2] == ("library", "application support") for r in areas):
                return None
            stop = max([len(hp) for hp in self.home_parts if _under(p, hp)], default=0) + 1
        q = os.path.dirname(path)
        while len(_parts(q)) > stop:
            try:
                hit = next((n for n in os.listdir(q) if fold(n) in PROFILE_MARKS), None)
            except OSError:
                hit = None  # 只能通過、不能列舉的上層
            if hit:
                return self._profile(f"{q}/{hit}")
            q = os.path.dirname(q)
        return None

    @staticmethod
    def _profile(where: str) -> str:
        return msg(f"有瀏覽器設定檔（{printable(where)}），裡面可能有書籤、密碼與登入狀態；請使用者自己處理",
                   f"it holds a browser profile ({printable(where)}), which may contain bookmarks, passwords and sign-ins; the user should handle it")

    def _inside_reason(self, path: str) -> str | None:
        """裡面有拒絕規則點名的資料夾（例如 ~/.cache/go-build 裡的 fuzz）。"""
        for r, _t in self._forms(_parts(path)):
            for e, why in NOT_REBUILDABLE:
                found = _find_below(path, rest_below(e, r))
                if found:
                    return msg(f"裡面有不能重建的資料（{printable(found)}）：", f"it contains data that cannot be rebuilt ({printable(found)}): ") + why()
        return None

    # ---- 全部檢查 ----

    def refuse(self, path: str, why: str) -> PccError:
        e = PccError(msg(f"拒絕處理這個位置：{printable(path)}（{why}）。", f"Refusing to handle this location: {printable(path)} ({why})."))
        e.why = why
        return e

    def check(self, raw: str, purpose: str, allow_git: bool = False) -> Target:
        """全部通過才回傳 Target；任何一項不符或無法確認就丟出 PccError。掃描也用這一個，建議的做法才會和清理一致。"""
        path = self.lexical(raw)
        why = self.rule_reason(path, purpose, leaf=False)
        if why:
            raise self.refuse(path, why)
        try:
            if purpose == TRASH:
                # 垃圾桶搬的是項目本身：最後一層是符號連結時只搬連結，不解析
                parent = resolve_local(os.path.dirname(path), self.mounts)
                real = parent.rstrip("/") + "/" + os.path.basename(path)
                if not self.mounts.find(real).local:
                    raise ResolveError("not-local", real)
            else:
                real = resolve_local(path, self.mounts)
            for cand in [real, *self.mounts.aliases(real)]:
                why = self.rule_reason(cand, purpose, leaf=False)
                if why:
                    raise self.refuse(path if cand == path else f"{path} -> {cand}", why)
            if self.mounts.is_point(real) or self.mounts.inside(real):
                raise self.refuse(real, msg("掛載點，或裡面有其他掛載點", "a mount point, or it contains another mount point"))
            st = os.lstat(real)
            pst = os.lstat(os.path.dirname(real))
        except ResolveError as e:
            texts = {
                "missing": msg(f"找不到：{e.path}", f"Not found: {e.path}"),
                "not-local": msg(f"不在本機檔案系統上（網路、FUSE 或特殊檔案系統），不處理：{e.path}", f"Not on a local file system (network, FUSE or special), not handled: {e.path}"),
                "unreadable": msg(f"沒有權限確認實際位置，不處理：{e.path}", f"No permission to verify the real location, not handled: {e.path}"),
                "loop": msg(f"符號連結太多層，不處理：{e.path}", f"Too many symbolic links, not handled: {e.path}"),
            }
            raise PccError(texts[e.code])
        except FileNotFoundError:
            raise PccError(msg(f"找不到：{real}", f"Not found: {real}"))
        except OSError as e:
            raise PccError(msg(f"無法檢查 {real}：{e.strerror}", f"Cannot check {real}: {e.strerror}"))
        is_dir, is_link = stat.S_ISDIR(st.st_mode), stat.S_ISLNK(st.st_mode)
        if purpose != TRASH and not is_dir:
            raise PccError(msg(f"不是資料夾：{real}", f"Not a folder: {real}"))
        if purpose == TRASH and not (is_dir or is_link or stat.S_ISREG(st.st_mode)):
            raise self.refuse(real, msg("不是一般的檔案或資料夾", "not a regular file or folder"))
        if st.st_dev != pst.st_dev:
            raise self.refuse(real, msg("和上層資料夾不在同一個檔案系統（掛載點或子磁碟區）", "not on the same file system as its parent (a mount point or subvolume)"))
        if st.st_uid != self.uid:
            raise self.refuse(real, msg("擁有者不是目前的使用者", "it is not owned by the current user"))
        why = None
        if not stat.S_ISREG(st.st_mode):
            why = self.rule_reason(path, purpose) or self.rule_reason(real, purpose)
        if not why:
            why = self._ident_reason(real, st, purpose)
        if not why:
            why = self._sync_reason(real, is_dir)
        if not why:
            why = self._git_reason(real, is_dir)
        if not why:
            why = self.trash_reason(real, is_dir) if purpose == TRASH else self.clear_reason(real)
        if not why:
            why = self._profile_reason(real, is_dir)
        if not why and is_dir:
            why = self._inside_reason(real)
        if why:
            raise self.refuse(real, why)
        target = Target(raw=raw, path=real, ident=(st.st_dev, st.st_ino), is_dir=is_dir, is_link=is_link, fs_dev=st.st_dev)
        if IS_MAC and purpose == TRASH and any(r[0] in ("desktop", "documents") for r, _t in self._forms(_parts(real))):
            if self._icloud_desktop():
                raise self.refuse(real, msg("「桌面」與「文件」看起來有開啟 iCloud 同步，", "Desktop and Documents appear to be synced with iCloud: ") + self._cloud())
            target.notes.append(msg("無法確定「桌面」與「文件」有沒有開啟 iCloud 同步。有開啟時，移到垃圾桶也會從 iCloud 與其他裝置移除；請使用者先到「系統設定 > Apple 帳號 > iCloud > iCloud 雲碟」確認",
                                    "Cannot tell for sure whether Desktop and Documents are synced with iCloud. If they are, moving an item to the Trash also removes it from iCloud and other devices; "
                                    "the user should check System Settings > Apple Account > iCloud > iCloud Drive first"))
        if is_dir:
            inside = find_nested(real, self.mounts)
            target.git_repos = inside.repos
            if inside.synced:
                raise self.refuse(real, msg(f"裡面有雲端同步資料夾：{inside.synced}；", f"it contains a cloud sync folder: {inside.synced}; ") + self._cloud())
            if inside.profile:
                raise self.refuse(real, self._profile(inside.profile))
            if inside.incomplete:
                raise self.refuse(real, msg("沒能把裡面檢查完（項目太多、沒有權限、在其他檔案系統，或只在雲端），不能確認裡面沒有瀏覽器設定檔或同步資料夾；請改為處理裡面較小的資料夾，或由使用者自己處理",
                                            "its content could not be checked completely (too many items, no permission, on another file system, or cloud-only), so it may hold a browser profile or sync folder; "
                                            "handle a smaller folder inside it, or let the user do it"))
            if target.git_repos and not allow_git:
                n = len(target.git_repos)
                raise self.refuse(real, msg(
                    f"裡面有 {n} 個 git 專案（例如 {target.git_repos[0]}），本工具不判斷是否已推送。使用者確認都不需要後，才加上 --allow-git-repos",
                    f"it contains {n} git repositories (e.g. {target.git_repos[0]}); this tool cannot tell whether they are pushed. "
                    "Add --allow-git-repos only after the user confirms none are needed"))
        return target

    @staticmethod
    def _git_reason(path: str, is_dir: bool) -> str | None:
        if is_dir and is_git_repo(path):
            return msg("git 專案的根目錄；請使用者確認已推送後自己處理", "the root of a git repository; the user should check it is pushed and handle it")
        q = path
        while q != "/":
            if fold(os.path.basename(q)) == ".git":
                return msg("在 .git 資料夾裡", "inside a .git folder")
            q = os.path.dirname(q)
        return None


def is_git_repo(path: str) -> bool:
    """只看名稱：有 .git（資料夾、檔案或連結），或是 bare repository 的形狀。不讀內容、不執行 git。"""
    if os.path.lexists(os.path.join(path, ".git")):
        return True
    return all(os.path.lexists(os.path.join(path, n)) for n in ("HEAD", "objects", "refs")) and os.path.isdir(os.path.join(path, "objects"))


def _is_artifact(path: str) -> bool:
    try:
        name = os.path.basename(path)
        return match(name, set(os.listdir(os.path.dirname(path))) - {name}, set(os.listdir(path)), rules()) is not None
    except OSError:
        return False


@dataclass
class Nested:
    repos: list = field(default_factory=list)   # git 專案（專案裡的專案不另外算）
    synced: str = ""                            # 第一個同步資料夾
    profile: str = ""                           # 第一個瀏覽器設定檔的檔案
    incomplete: bool = False                    # 沒有找完


def find_nested(path: str, mounts: MountTable) -> Nested:
    """資料夾裡的 git 專案、同步資料夾與瀏覽器設定檔，只看名稱。找到後兩種就停（結果一定是拒絕）。"""
    res, stats = Nested(), WalkStats()
    for p, depth, dirs, files in walk(path, mounts, stats, time.monotonic() + CHECK_SECONDS):
        for n, _ in dirs + files:
            f = fold(n)
            if f in _SYNC_MARKS or _SYNC_DB.match(f):
                res.synced = p
                return res
            if f in PROFILE_MARKS:
                res.profile = f"{p.rstrip('/')}/{n}"
                return res
        # 走訪是深度優先，同一個專案裡的資料夾會連在一起，只要和最後一個比
        if depth and not (res.repos and is_under(p, res.repos[-1])) and is_git_repo(p):
            res.repos.append(p)
    res.incomplete = bool(stats.truncated or stats.errors or stats.mounts or stats.dataless)
    return res


def find_git(path: str, mounts: MountTable) -> list[str]:
    return find_nested(path, mounts).repos


def _find_below(path: str, tail: tuple) -> str | None:
    """path 底下有沒有 tail 這幾層（不分大小寫，可以用 *）。tail 是空的時候回傳 None。"""
    if not tail:
        return None
    try:
        names = [n for n in os.listdir(path) if fnmatchcase(fold(n), tail[0])]
    except OSError:
        return None  # 讀不到的資料夾由 find_nested 拒絕
    for n in names:
        p = f"{path.rstrip('/')}/{n}"
        found = p if len(tail) == 1 else _find_below(p, tail[1:])
        if found:
            return found
    return None
