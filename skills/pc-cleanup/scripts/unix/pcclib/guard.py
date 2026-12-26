"""清理前的安全檢查：哪些位置不能清、為什麼。

流程（每次都做兩遍：試跑時一次、真的要刪之前再一次）：
1. 只看字串：形式、系統資料夾、家目錄、個人資料夾、機密、設定與瀏覽器設定檔、工具自己管理的位置。
2. 逐層解析實際位置（不碰網路磁碟），對實際位置和經由其他掛載點的別名再做一次同樣的字串檢查。
3. 用裝置與 inode 編號比對受保護的資料夾，擋下大小寫、Unicode 組合方式、firmlink、bind mount 造成的別名。
4. 檢查檔案系統、掛載點、擁有者、git 專案。
5. 永久刪除（clear-folder、clean-old-files）另外要求它看起來真的是快取或暫存，否則拒絕。

比對名稱時一律不分大小寫與 Unicode 組合方式，在大小寫有別的 Linux 上會多擋一些，這是刻意的。
"""
from __future__ import annotations

import os
import pwd
import re
import stat
from dataclasses import dataclass, field

from .common import PccError, home_dir, printable
from .fsutil import MountTable, ResolveError, WalkStats, fold, resolve_local, walk
from .i18n import msg

CLEAR, OLD, TRASH = "clear", "old", "trash"

# ---- 名單（全部用 fold 後的小寫比對） ----

# 根目錄底下的系統資料夾：本身與底下都不能動（/lib、/lib64 等用開頭比對）
SYSTEM_TOP = {"usr", "etc", "bin", "sbin", "boot", "opt", "var", "sys", "proc", "dev", "run", "root", "srv", "snap", "nix", "gnu", "init",
              "lost+found", "system", "library", "applications", "network", "cores", "private", "efi", "ostree", "sysroot"}
# 只擋本身：底下是各使用者、各磁碟或暫存
TOP_SELF_ONLY = {"home", "users", "mnt", "media", "volumes", "tmp"}

PERSONAL = {"documents", "desktop", "downloads", "pictures", "movies", "music", "videos", "public", "templates", "dropbox", "onedrive",
            "google drive", "googledrive", "my drive", "nextcloud", "owncloud", "box", "box sync", "sync", "pcloud drive", "pclouddrive", "mega",
            "megasync", "proton drive", "icloud drive", "creative cloud files", "syncthing", "seafile",
            "文件", "桌面", "下載", "圖片", "影片", "音樂", "公共", "範本", "模板", "视频", "图片", "音乐", "下载", "文档"}
PERSONAL_PREFIX = ("dropbox", "onedrive", "google drive", "creative cloud")
SYNCED = [("library", "mobile documents"), ("library", "cloudstorage")]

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
              (".var", "app"), ("snap",), (".mozilla",), (".mozilla", "firefox"), ("library",), ("library", "caches"),
              ("library", "application support"), ("library", "containers"), ("library", "group containers"), ("library", "developer"),
              ("library", "developer", "xcode"), ("library", "developer", "coresimulator"), ("library", "launchagents"), ("library", "fonts"),
              ("library", "services"), ("library", "logs")]

# 瀏覽器的使用者資料根目錄：書籤、密碼、登入狀態都在裡面，只有下面 CACHE_NAMES 的快取資料夾可以清
BROWSER_ROOTS = [(".config", n) for n in ("google-chrome", "google-chrome-beta", "google-chrome-unstable", "chromium", "microsoft-edge",
                                          "microsoft-edge-beta", "microsoft-edge-dev", "vivaldi", "opera", "bravesoftware")]
BROWSER_ROOTS += [("library", "application support", *n) for n in (
    ("google",), ("chromium",), ("microsoft edge",), ("bravesoftware",), ("vivaldi",), ("com.operasoftware.opera",), ("arc",), ("firefox",),
    ("librewolf",), ("orion",), ("zen",), ("thunderbird",))]
BROWSER_ROOTS += [(".mozilla", "firefox"), (".librewolf",), (".thunderbird",), (".zen",), ("snap", "firefox"), ("snap", "chromium"), ("snap", "thunderbird")]

# 由工具自己管理、直接刪檔會壞掉或官方要求用指令清的位置：不給 clear-folder／clean-old-files，改用官方指令
TOOL_MANAGED = [
    ((".cache", "uv"), "uv cache clean"), ((".npm",), "npm cache clean --force"), ((".cargo",), "https://doc.rust-lang.org/cargo/guide/cargo-home.html#clearing-the-cache"),
    ((".rustup",), "rustup toolchain uninstall"), ((".gradle",), "gradle --stop"), ((".m2",), "mvn dependency:purge-local-repository"),
    (("go", "pkg"), "go clean -modcache"), ((".local", "share", "pnpm"), "pnpm store prune"), (("library", "pnpm"), "pnpm store prune"),
    ((".local", "share", "containers"), "podman system prune"), (("library", "containers", "com.docker.docker"), "docker system prune"),
    (("library", "developer", "coresimulator"), "xcrun simctl delete unavailable"), (("library", "developer", "xcode", "archives"), "Xcode > Window > Organizer"),
    ((".local", "share", "flatpak"), "flatpak uninstall --unused"), ((".ollama",), "ollama rm <model>"), ((".conda",), "conda clean --all"),
    ((".cache", "pre-commit"), "pre-commit clean"), ((".cache", "bazel"), "bazel clean --expunge"), (("library", "caches", "bazel"), "bazel clean --expunge"),
    # JetBrains 與 Android Studio 的「快取」裡有本機歷程（Local History），刪了救不回來
    ((".cache", "jetbrains"), "IDE > File > Invalidate Caches"), (("library", "caches", "jetbrains"), "IDE > File > Invalidate Caches"),
]

# ~/Library/Caches 裡由 macOS 自己管理、名稱不是 com.apple. 開頭的資料夾
APPLE_CACHES = {"cloudkit", "familycircle", "familycircled", "geoservices", "passkit", "gamekit", "askpermissiond"}

# 一看就知道是產生出來的快取：不論在哪裡，路徑中有這個名稱就算
GENERATED_NAMES = {"code cache", "gpucache", "shadercache", "grshadercache", "graphitedawncache", "dawncache", "dawngraphitecache", "dawnwebgpucache",
                   "cacheddata", "cachedextensionvsixs", "startupcache", "_cacache", "deriveddata", "__pycache__", ".pytest_cache", ".mypy_cache",
                   ".ruff_cache", ".parcel-cache", ".turbo"}
# 一般的快取名稱：專案的原始碼裡也可能有叫 cache 的資料夾，所以只有在家目錄的程式資料區（. 開頭的資料夾、~/Library、~/snap）裡才算
CACHE_NAMES = GENERATED_NAMES | {".cache", "cache", "caches", "cache2", "go-build"}


@dataclass
class Target:
    raw: str
    path: str                 # 實際位置（trash：上層已解析，最後一層保持原樣）
    ident: tuple[int, int]    # （裝置, inode）
    is_dir: bool
    is_link: bool
    fs_dev: int
    git_repos: list = field(default_factory=list)


def _parts(path: str) -> tuple[str, ...]:
    p = tuple(fold(x) for x in path.split("/") if x)
    # macOS：/System/Volumes/Data/Users 就是 /Users；/private/var 就是 /var
    if p[:3] == ("system", "volumes", "data"):
        p = p[3:]
    if len(p) > 1 and p[0] == "private" and p[1] in ("var", "tmp", "etc"):
        p = p[1:]
    return p


def is_personal(name: str) -> bool:
    return name in PERSONAL or name.startswith(PERSONAL_PREFIX)


def _user_dirs(home: str) -> list[tuple[str, ...]]:
    """~/.config/user-dirs.dirs 裡的個人資料夾（名稱可能是「文件」「下載」等）。只取 XDG_*_DIR 的路徑。"""
    res = []
    try:
        cfg = os.path.join(home, ".config", "user-dirs.dirs")
        with open(cfg, encoding="utf-8", errors="surrogateescape") as f:
            for line in f.read(65536).split("\n"):
                m = re.match(r'^\s*XDG_[A-Z]+_DIR="(.*)"\s*$', line)
                if m:
                    p = m.group(1).replace("$HOME", home)
                    # 設定成家目錄本身表示「沒有這個資料夾」
                    if p.startswith("/") and os.path.normpath(p) != home:
                        res.append(_parts(os.path.normpath(p)))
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
            candidates.append(os.path.normpath(pwd.getpwuid(self.uid).pw_dir))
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
        self.extra_personal = [p for h in self.homes for p in _user_dirs(h)]
        self.sessions = [_parts(s) for s in ([session, os.path.realpath(session)] if session else [])]
        self._idents: dict | None = None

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

    def rule_reason(self, path: str, purpose: str) -> str | None:
        """只看字串的規則。回傳拒絕的原因；可以時回傳 None。"""
        p = _parts(path)
        if not p:
            return msg("檔案系統的根目錄", "the root of the file system")
        for hp in self.home_parts:
            if hp[:len(p)] == p:
                return msg("家目錄本身或它的上層", "the home folder itself or one of its parents")
        for sp in self.sessions:
            if p[:len(sp)] == sp or sp[:len(p)] == p:
                return msg("這次清理的工作階段資料夾（紀錄在裡面）或它的上層", "this cleanup's session folder (it holds the logs) or one of its parents")
        homes = [hp for hp in self.home_parts if p[:len(hp)] == hp]
        for ep in self.extra_personal:
            if p == ep or ep[:len(p)] == p or (purpose != TRASH and p[:len(ep)] == ep):
                return self._personal(purpose)
        if homes:
            hp = max(homes, key=len)
            return self._home_reason(p[len(hp):], purpose)
        return self._system_reason(p, purpose)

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
        # 掛到其他地方的個人資料夾、機密（例如 /mnt/data/Documents、/home/別人/.ssh）
        if any(x in (".ssh", ".gnupg", "keychains", "keyrings") for x in p):
            return self._secret()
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

        if is_personal(r[0]) and (purpose != TRASH or len(r) == 1):
            return self._personal(purpose)
        if any(under(e) for e in SYNCED):
            return msg("iCloud 或其他雲端硬碟的同步資料夾，移走會同步刪除雲端與其他裝置上的檔案", "an iCloud or other cloud sync folder; removing items also removes them from the cloud and other devices")
        if purpose == OLD and r == ("library", "logs"):
            return None  # 只刪舊的紀錄檔，資料夾本身與新檔案都會留著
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
        if r == (".cache", "huggingface") or (r[:2] == (".cache", "huggingface") and r[2] in ("token", "stored_tokens")):
            return msg("裡面有 Hugging Face 的登入 token；只能處理底下的 hub、xet、assets", "it holds the Hugging Face login token; only hub, xet or assets inside it can be handled")
        if r[0] == "library" and r[1:2] == ("caches",) and purpose != TRASH and (r[2].startswith("com.apple.") or r[2] in APPLE_CACHES):
            return msg("macOS 自己管理的快取", "a cache managed by macOS itself")
        if (r[:2] == (".var", "app") or r[0] == "snap") and not any(x in CACHE_NAMES for x in r[2:]):
            return msg("Flatpak 或 snap 程式的資料；請用 flatpak uninstall --delete-data 或 snap remove", "data of a Flatpak or snap app; use flatpak uninstall --delete-data or snap remove")
        if r[0] == "library" and len(r) == 2:
            return msg("系統管理的 ~/Library 資料夾", "a ~/Library folder managed by the system")
        if len(r) >= 3 and r[:2] in (("library", "containers"), ("library", "group containers"), ("library", "application support")) and "com.apple." in r[2] \
                and not any(x in CACHE_NAMES for x in r[3:]):
            return msg("macOS 內建程式的資料", "data of a built-in macOS app")
        for b in BROWSER_ROOTS:
            if under(b) and not any(x in CACHE_NAMES for x in r[len(b):]):
                return msg("瀏覽器或郵件程式的設定檔（書籤、密碼、登入狀態）；只能處理裡面的快取資料夾",
                           "a browser or mail profile (bookmarks, passwords, sign-ins); only cache folders inside it can be handled")
        if purpose != TRASH:
            if any(x.startswith("androidstudio") for x in r):
                return msg("Android Studio 的快取裡有本機歷程（Local History），請在 IDE 用 File > Invalidate Caches", "the Android Studio cache holds Local History; use File > Invalidate Caches in the IDE")
            for e, cmd in TOOL_MANAGED:
                if under(e):
                    return msg(f"由工具自己管理，請用官方做法：{cmd}", f"managed by its own tool; use the official method: {cmd}")
        return None

    def cache_reason(self, path: str, tag: bool = False) -> str | None:
        """永久刪除的正向條件：必須在暫存位置，或名稱看起來是快取。"""
        p = _parts(path)
        homes = [hp for hp in self.home_parts if p[:len(hp)] == hp]
        r = p[len(max(homes, key=len)):] if homes else p
        if not homes and (p[0] == "tmp" or p[:2] in (("var", "tmp"), ("var", "folders"))):
            return None
        if any(x in GENERATED_NAMES for x in r):
            return None
        app_area = homes and (r[0].startswith(".") or r[0] in ("library", "snap"))
        if app_area and (any(x in CACHE_NAMES for x in r) or r[:2] == ("library", "logs")):
            return None
        # CACHEDIR.TAG：工具自己標記「這個資料夾可以重新產生」（https://bford.info/cachedir/）
        if tag and os.path.lexists(os.path.join(path, "CACHEDIR.TAG")):
            return None
        return msg("看起來不是快取或暫存（路徑中沒有快取資料夾的名稱）；要移除時改用 trash 丟垃圾桶",
                   "it does not look like a cache or temp folder (no cache folder name in the path); use trash to remove it")

    # ---- 3. inode 比對 ----

    def _protected_idents(self) -> tuple[dict, dict]:
        """受保護資料夾的（裝置, inode）。self_only：只擋本身；deep：本身與底下都擋（不含家目錄這類「底下可以」的）。"""
        if self._idents is None:
            self_only, personal = {}, {}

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
                    if is_personal(f):
                        add(personal, os.path.join(h, n))
                    if any(e[0] == f for e in SECRET if len(e) == 1):
                        add(personal, os.path.join(h, n))
                for n in ("Library/Mobile Documents", "Library/CloudStorage", "Library/Keychains", ".local/share/keyrings"):
                    add(personal, os.path.join(h, n))
                for n in (".config", ".local", ".local/share", ".cache", "Library", "Library/Caches", "Library/Application Support"):
                    add(self_only, os.path.join(h, n))
            for n in ("/", "/usr", "/etc", "/bin", "/sbin", "/lib", "/boot", "/opt", "/var", "/System", "/Library", "/Applications", "/tmp", "/root"):
                add(self_only, n)
            self._idents = (self_only, personal)
        return self._idents

    def _ident_reason(self, path: str, st: os.stat_result, purpose: str) -> str | None:
        self_only, personal = self._protected_idents()
        me = (st.st_dev, st.st_ino)
        if me in self_only or me in personal:
            return msg(f"和受保護的資料夾是同一個位置：{(self_only.get(me) or personal.get(me))}",
                       f"it is the same location as a protected folder: {(self_only.get(me) or personal.get(me))}")
        q = os.path.dirname(path)
        while True:
            try:
                qs = os.lstat(q)
            except OSError:
                return msg("上層資料夾無法檢查", "a parent folder could not be checked")
            hit = personal.get((qs.st_dev, qs.st_ino))
            if hit and (purpose != TRASH or not is_personal(fold(os.path.basename(hit)))):
                return msg(f"在受保護的資料夾裡：{hit}", f"it is inside a protected folder: {hit}")
            if q == "/":
                return None
            q = os.path.dirname(q)

    # ---- 全部檢查 ----

    def refuse(self, path: str, why: str) -> PccError:
        return PccError(msg(f"拒絕處理這個位置：{printable(path)}（{why}）。", f"Refusing to handle this location: {printable(path)} ({why})."))

    def check(self, raw: str, purpose: str, allow_git: bool = False) -> Target:
        """全部通過才回傳 Target；任何一項不符或無法確認就丟出 PccError。"""
        path = self.lexical(raw)
        why = self.rule_reason(path, purpose)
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
                why = self.rule_reason(cand, purpose)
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
        why = self._ident_reason(real, st, purpose)
        if not why and purpose != TRASH:
            why = self.cache_reason(real, tag=True)
        if not why:
            why = self._git_reason(real, is_dir)
        if why:
            raise self.refuse(real, why)
        target = Target(raw=raw, path=real, ident=(st.st_dev, st.st_ino), is_dir=is_dir, is_link=is_link, fs_dev=st.st_dev)
        if is_dir:
            target.git_repos = find_git(real, self.mounts)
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


def find_git(path: str, mounts: MountTable, limit: int = 20) -> list[str]:
    """資料夾裡（不含本身）的 git 專案，只看名稱。"""
    res = []
    for p, depth, dirs, _files in walk(path, mounts, WalkStats()):
        if depth and is_git_repo(p):
            res.append(p)
            if len(res) >= limit:
                break
            dirs.clear()
    return res


def precheck(guard: Guard, path: str, purpose: str = CLEAR) -> bool:
    """掃描時判斷「之後能不能用 clear-folder」，只看字串規則，不丟例外。"""
    try:
        p = guard.lexical(path)
    except PccError:
        return False
    return guard.rule_reason(p, purpose) is None and guard.cache_reason(p) is None
