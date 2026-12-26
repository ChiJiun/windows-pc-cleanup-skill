"""清理前的安全檢查：每一條拒絕規則。"""
from __future__ import annotations

import os
import secrets
import unittest
from unittest import mock

from helper import IS_LINUX, IS_MAC, Base

from pcclib import allowlist, common
from pcclib import guard as g
from pcclib.common import PccError
from pcclib.fsutil import Mount, MountTable, parse_mountinfo

SYSTEM = ["/", "/usr", "/usr/local", "/usr/local/share/cache", "/etc", "/etc/cache", "/bin", "/sbin", "/lib", "/lib64", "/libx32", "/var", "/var/cache", "/var/cache/apt/archives", "/var/log",
          "/opt", "/opt/x/cache", "/boot", "/root", "/run", "/srv", "/proc", "/sys", "/dev", "/snap", "/nix/store", "/System", "/System/Library/Caches", "/Library", "/Library/Caches", "/Applications", "/Applications/X.app",
          "/private", "/private/var", "/private/etc", "/private/var/db", "/private/var/folders", "/private/var/folders/ab", "/home", "/Users", "/mnt", "/media", "/Volumes", "/tmp", "/var/tmp", "/private/tmp",
          "/System/Volumes/Data", "/System/Volumes/Data/usr", "/System/Volumes/Data/Library/Caches", "/USR", "/ETC/x"]
PERSONAL = ["Documents", "Desktop", "Downloads", "Pictures", "Movies", "Music", "Videos", "Public", "文件", "下載"]
CLOUD = ["Dropbox", "Dropbox (Personal)", "Dropbox-Work", "OneDrive", "OneDrive - Contoso", "Google Drive", "GoogleDrive", "My Drive", "iCloud Drive", "Nextcloud", "Nextcloud2", "ownCloud", "Sync", "Box",
         "MEGA", "Proton Drive", "pCloudDrive", "Seafile", "Syncthing", "Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage/OneDrive-Personal", "Documents/Dropbox", "Documents/sync", "work/Nextcloud"]
SECRET = [".ssh", ".ssh/cache", ".gnupg", ".aws", ".kube", ".docker", ".netrc", ".password-store", ".config/gcloud", ".config/gh", ".local/share/keyrings", ".claude", ".codex", ".cache/keyring-ab12",
          "Library/Keychains", "Library/Keychains/x", "Library/Mail", "Library/Messages", "Library/Cookies", "Library/Preferences", "Library/Application Support/MobileSync/Backup"]
WHOLE = [".config", ".local", ".local/share", ".cache", ".var", ".var/app", ".mozilla", "snap", "Library", "Library/Caches", "Library/Application Support", "Library/Containers", "Library/Developer", "Library/LaunchAgents", "Library/Fonts"]
BROWSER = [".config/google-chrome", ".config/google-chrome/Default", ".config/chromium", ".config/BraveSoftware/Brave-Browser", ".mozilla/firefox/ab.default", ".config/mozilla/firefox", ".config/mozilla/firefox/ab.default", ".config/mozilla/firefox/ab.default/cache2", "Library/Application Support/Google/Chrome",
           "Library/Application Support/Google/Chrome/Default", "Library/Application Support/Firefox/Profiles", "snap/firefox/common", ".var/app/org.mozilla.firefox", ".var/app/org.mozilla.firefox/data"]
MANAGED = [".cache/uv", ".npm", ".npm/_cacache", ".cargo/registry/cache", ".rustup", ".gradle/caches", ".m2/repository", "go/pkg/mod", ".local/share/pnpm/store", "Library/pnpm/store",
           "Library/Developer/CoreSimulator/Caches", "Library/Developer/Xcode/Archives", ".local/share/flatpak", "Library/Containers/com.docker.docker", ".cache/pypoetry", ".cache/pypoetry/virtualenvs/x", ".cache/JetBrains", ".cache/JetBrains/IdeaIC2025.3/caches", "Library/Caches/JetBrains", "Library/Caches/bazel",
           ".cache/Google", ".cache/Google/AndroidStudio2025.1", "Library/Caches/Google/AndroidStudio2025.1"]
NOT_CACHE = ["projects", "projects/app", "projects/app/src/cache", "projects/app/node_modules", "projects/app/target", ".config/myapp", ".local/share/myapp", "Library/Application Support/MyApp",
             # 路徑裡有 cache 或 DerivedData 這些字，但不是已知的快取位置
             ".dotfiles/lua/cache", ".config/nvim/lua/cache", ".config/myapp/Cache", "research/DerivedData", "Library/Application Support/MyApp/Cache", ".myapp/cache", ".config/Code/User/globalStorage/x/Cache",
             ".config/google-chrome/Default/Extensions/abc/Cache", ".turbo", "Library/Developer/Xcode/UserData", ".var/app/org.x/data/cache", "snap/x/common/cache"]
LOST = [".cache/rclone", ".cache/rclone/vfs", ".cache/rclone/vfs/remote/a", "Library/Caches/rclone", ".cache/onedriver", ".cache/lm-studio", ".cache/lm-studio/conversations", ".cache/zsh", ".cache/huggingface/lerobot",
        ".cache/huggingface/accelerate", ".cache/chrome-devtools-mcp", ".cache/chrome-devtools-mcp/chrome-profile", ".cache/chrome-devtools-mcp/chrome-profile/Default", ".cache/ms-playwright-mcp",
        ".cache/ms-playwright-mcp/mcp-chrome-ab12", "Library/Caches/ms-playwright-mcp", "Library/Caches/ms-playwright-mcp/mcp-chrome-ab12", ".cache/ms-playwright/mcp-chrome-profile", ".cache/cliphist", ".cache/deno/location_data",
        ".cache/go-build/fuzz", ".cache/JetBrains", ".cache/JetBrains/IdeaIC2025.3/LocalHistory", "Library/Caches/JetBrains", ".cache/Google/AndroidStudio2025.1", "Library/Caches/Google/AndroidStudio2025.1"]
# 同一個程式裝成 Flatpak、snap 或 macOS 沙盒版時的位置
WRAPPED = {".cache/": (".var/app/org.x.App/cache/", "snap/app/common/.cache/", "snap/app/12/.cache/"), "Library/Caches/": ("Library/Containers/org.x.App/Data/Library/Caches/", "Library/Group Containers/AB.org.x/Library/Caches/")}


def wrapped(rel):
    """標準位置，以及 Flatpak、snap、沙盒裡對應的位置。"""
    return [rel] + [pre + rel[len(k):] for k, v in WRAPPED.items() if rel.startswith(k) for pre in v]


OK_CLEAR = [".cache/pip", ".cache/google-chrome", ".cache/mozilla/firefox/ab.default/cache2", ".cache/huggingface/hub", ".config/google-chrome/Default/Code Cache", ".config/Code/CachedData", ".var/app/org.mozilla.firefox/cache/mozilla/firefox",
            "snap/firefox/common/.cache/mozilla/firefox", "Library/Caches/Homebrew", "Library/Caches/Google/Chrome", "Library/Application Support/Code/CachedData", "Library/Developer/Xcode/DerivedData",
            "Library/Containers/org.x.App/Data/Library/Caches/pip", ".config/google-chrome/Profile 2/Cache", ".config/BraveSoftware/Brave-Browser/Default/GPUCache", ".config/Slack/Cache/Cache_Data",
            ".config/discord/Partitions/abc/Cache", ".var/app/com.google.Chrome/config/google-chrome/Default/Code Cache", ".yarn/berry/cache", "projects/app/__pycache__", "projects/.mypy_cache"]


class Rules(Base):
    """只看字串的規則：不需要真的有那個資料夾，兩個平台都驗證全部的規則。"""

    def setUp(self):
        super().setUp()
        self.g = g.Guard(MountTable.load())

    def reason(self, path, purpose=g.CLEAR):
        return self.g.rule_reason(self.g.lexical(path), purpose) or (self.g.clear_reason(path) if purpose != g.TRASH else None)

    def test_system_folders(self):
        for p in SYSTEM:
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                with self.subTest(p, purpose=purpose):
                    self.assertIsNotNone(self.g.rule_reason(self.g.lexical(p), purpose))

    def test_home_and_parents(self):
        p = self.home
        while p != "/":
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                self.assertIsNotNone(self.g.rule_reason(p, purpose), p)
            p = os.path.dirname(p)
        self.assertIsNotNone(self.g.rule_reason("/home/someone-else", g.TRASH))
        self.assertIsNotNone(self.g.rule_reason("/Users/someone-else", g.TRASH))

    def test_personal_secret_and_whole_folders(self):
        for rel in PERSONAL + SECRET + WHOLE:
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                with self.subTest(rel, purpose=purpose):
                    self.assertIsNotNone(self.g.rule_reason(self.path(rel), purpose))

    def trash_ok(self, rel, is_dir=False, guard=None):
        x = guard or self.g
        p = x.lexical(rel if rel.startswith("/") else self.path(rel))
        return not (x.rule_reason(p, g.TRASH) or x.trash_reason(p, is_dir))

    def test_inside_personal_folders_only_trash_is_allowed(self):
        for rel in ("Documents/a", "Downloads/x/cache", "Desktop/.cache", "Movies/a.mov", "下載/x"):
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.CLEAR), rel)
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.OLD), rel)
            self.assertTrue(self.trash_ok(rel), rel)
        for rel in ("Public/a", "Templates/a", "Pictures/Photos Library.photoslibrary", "Pictures/Photos Library.photoslibrary/originals/0/a.heic", "Documents/backup/.ssh/id"):
            self.assertFalse(self.trash_ok(rel), rel)

    def test_cloud_sync_folders_are_never_touched(self):
        """同步資料夾本身與底下，三種用途都不行。"""
        for rel in CLOUD:
            for sub in ("", "/work/report.txt", "/cache", "/a/node_modules/__pycache__"):
                for purpose in (g.CLEAR, g.OLD, g.TRASH):
                    with self.subTest(rel + sub, purpose=purpose):
                        self.assertIn("cloud sync", self.g.rule_reason(self.path(rel + sub), purpose))
        self.assertIsNotNone(self.g.rule_reason("/data/Dropbox/x", g.TRASH))
        for rel in ("Documents/sync-notes.txt", "Documents/work/box/x", "projects/dropbox-sdk"):  # 只是名稱相近
            self.assertIsNone(self.g.rule_reason(self.path(rel), g.TRASH), rel)

    def test_trash_accepts_only_known_kinds(self):
        for rel in (".cache/pip", "Library/Caches/Homebrew", ".config/Code/CachedData", "Library/Developer/Xcode/DerivedData/App-abc", "/tmp/x", "/var/tmp/x"):
            self.assertTrue(self.trash_ok(rel), rel)
        for rel in (".config/nvim", ".config/myapp/cache", ".local/share/myapp", ".local/share/myapp/cache", ".myapp", ".bashrc", ".vscode/extensions", "Library/Application Support/MyApp", "Library/Developer/Xcode/UserData",
                    "projects", "projects/app/src", "notes.txt", "VMs/disk.qcow2", ".npm/_cacache", ".cargo/registry", "/data/x", "/mnt/data/cache/x"):
            self.assertFalse(self.trash_ok(rel, True), rel)

    def test_data_that_cannot_be_rebuilt(self):
        for rel in LOST:
            for x in wrapped(rel):
                for purpose in (g.CLEAR, g.OLD, g.TRASH):
                    with self.subTest(x, purpose=purpose):
                        self.assertIsNotNone(self.g.rule_reason(self.path(x), purpose))

    def test_unknown_caches_are_never_deleted_permanently(self):
        """放在快取位置不代表可以重建：名單外的任何名稱都不能永久刪除，最多移到垃圾桶。"""
        for base in (".cache", "Library/Caches", "Library/Logs"):
            for name in ("some-app", "demo", "com.vendor.app", "pip2", "Default/Cache", "x-" + secrets.token_hex(4)):
                for rel in wrapped(f"{base}/{name}"):
                    for purpose in (g.CLEAR, g.OLD):
                        with self.subTest(rel, purpose=purpose):
                            self.assertIn("not in the list of known caches", self.reason(self.path(rel), purpose))
                    self.assertTrue(self.trash_ok(rel), rel)
        for rel in (".config/Code/ShaderCache", ".config/Cursor/Cache", ".config/vivaldi/Default/Code Cache", ".cache/coursier/arc", ".cache/node/x", ".cache/huggingface/assets"):
            self.assertIsNotNone(self.reason(self.path(rel)), rel)
            self.assertTrue(self.trash_ok(rel), rel)

    def test_whole_cache_layers_are_refused(self):
        for rel in (".cache", "Library/Caches", "Library/Logs", ".var/app/org.x.App/cache", ".var/app/org.x.App", "snap/app/common/.cache", "snap/app/common", "Library/Containers/org.x.App/Data/Library/Caches",
                    "Library/Containers/com.apple.Safari/Data/Library/Caches/pip"):
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                with self.subTest(rel, purpose=purpose):
                    self.assertIsNotNone(self.g.rule_reason(self.path(rel), purpose))

    def test_every_listed_cache_has_evidence_and_is_accepted(self):
        self.assertEqual(len({k.id for k in allowlist.KNOWN}), len(allowlist.KNOWN))
        for k in allowlist.KNOWN + allowlist.KNOWN_NAMES:
            with self.subTest(k.name):
                self.assertTrue(k.name)
                for text in (k.what, k.why):
                    self.assertEqual(len(text), 2)
                    self.assertTrue(all(isinstance(x, str) and len(x) > 3 for x in text), text)
                self.assertRegex(k.source, r"^https://[^/]+/.+")
        for k in allowlist.KNOWN:
            self.assertIn(k.risk, ("A", "B"))
            self.assertTrue(k.linux or k.mac, k.id)
            self.assertFalse(any(x.startswith("Library/") for x in k.linux) or any(x.startswith(".config") for x in k.mac), k.id)
            for rel in k.linux + k.mac:
                with self.subTest(k.id, rel=rel):
                    self.assertGreaterEqual(rel.count("/"), 2 if rel.startswith("Library") else 1)  # 不能是整層
                    if rel.startswith((".config/", "Library/Application Support/")):
                        self.assertTrue(k.subs, "設定資料夾裡一定要列出是哪些子資料夾")
                        self.assertIsNotNone(self.reason(self.path(rel)))
                        for x in ("User", "Default", "Default/Local Storage", "Local State", "Default/User/Cache"):
                            self.assertIsNotNone(self.reason(self.path(rel, x)), x)
                    for sub in k.subs or ("",):
                        for x in wrapped(f"{rel}/{sub}".rstrip("/")):
                            self.assertIsNone(self.reason(self.path(x)), x)

    def test_folders_moved_by_environment(self):
        """XDG_CONFIG_HOME 等把資料夾搬到別處：照標準位置的規則查。"""
        env = {"XDG_CONFIG_HOME": self.path("cfg"), "XDG_DATA_HOME": self.path("Documents/data"), "XDG_CACHE_HOME": self.path("xcache"), "GNUPGHOME": self.path("Documents/keys"), "HF_HOME": "/data/hf"}
        with mock.patch.dict(os.environ, env):
            x = g.Guard(MountTable.load())
        for rel in ("cfg", "cfg/google-chrome", "cfg/google-chrome/Default", "cfg/mozilla/firefox/a", "cfg/gh", "Documents/data", "Documents/data/keyrings", "Documents/keys", "Documents/keys/x", "xcache", "xcache/rclone/vfs"):
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                self.assertIsNotNone(x.rule_reason(self.path(rel), purpose), rel)
        self.assertIsNotNone(x.rule_reason("/data/hf/token", g.TRASH))
        self.assertIsNotNone(x.rule_reason("/data", g.TRASH))
        self.assertFalse(self.trash_ok("cfg/nvim", guard=x))
        self.assertFalse(self.trash_ok("Documents/data/myapp", guard=x))
        self.assertTrue(self.trash_ok("Documents/other", guard=x))
        self.assertIsNone(x.rule_reason(self.path("xcache/pip"), g.CLEAR) or x.clear_reason(self.path("xcache/pip")))
        self.assertIsNotNone(x.rule_reason(self.path("xcache/uv"), g.CLEAR))
        # 名稱看不出是快取的位置，不會因為環境變數就變成可以永久刪除
        with mock.patch.dict(os.environ, XDG_CACHE_HOME=self.path("stuff")):
            y = g.Guard(MountTable.load())
        self.assertIsNotNone(y.clear_reason(self.path("stuff/x")))

    def test_home_with_two_leading_slashes(self):
        """normpath 會保留開頭的 //；以前往上找會停不下來。"""
        with mock.patch.dict(os.environ, HOME="/" + self.home, XDG_CONFIG_HOME="//cfg"):
            self.assertEqual(common.home_dir(), self.home)
            self.assertEqual(common.env_path("XDG_CONFIG_HOME"), "/cfg")
            x = g.Guard(MountTable.load())
            self.assertIsNotNone(x.rule_reason(self.home, g.TRASH))
            x._protected_idents()

    def test_browser_profiles(self):
        for rel in BROWSER:
            for purpose in (g.CLEAR, g.TRASH):
                with self.subTest(rel, purpose=purpose):
                    self.assertIsNotNone(self.g.rule_reason(self.path(rel), purpose))

    def test_tool_managed_and_non_cache(self):
        for rel in MANAGED + NOT_CACHE:
            with self.subTest(rel):
                self.assertIsNotNone(self.reason(self.path(rel)))
                self.assertIsNotNone(self.reason(self.path(rel), g.OLD))
        for rel in MANAGED:
            self.assertFalse(self.trash_ok(rel), rel)

    def test_real_caches_are_allowed(self):
        for rel in OK_CLEAR:
            with self.subTest(rel):
                self.assertIsNone(self.reason(self.path(rel)))

    def test_case_and_unicode_variants(self):
        for rel in ("DOCUMENTS", "documents/x", ".SSH", "LIBRARY/Keychains", ".Config", "library/caches"):
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.CLEAR), rel)
        self.assertIsNotNone(self.g.rule_reason(self.home.upper(), g.TRASH))
        # 「é」的兩種寫法是同一個名稱
        self.assertEqual(g._parts("/x/caf\u00e9"), g._parts("/x/cafe\u0301"))

    def test_listed_names_must_match_exactly_on_linux(self):
        """Linux 上大小寫不同就是別的資料夾，不能算在永久刪除的名單裡；macOS 的磁碟通常不分大小寫，維持不分。"""
        for rel in (".cache/PIP", ".cache/Pip/x", ".CACHE/pip", ".config/claude/Cache", ".config/claude/cache", ".config/Claude/cache", ".config/Slack/cache", ".config/google-chrome/default/Cache", ".config/discord/partitions/a/Cache",
                    ".cache/HuggingFace/hub", ".Yarn/berry/cache", "projects/app/__PYCACHE__", "projects/.Mypy_cache", ".var/app/org.x.App/cache/PIP", "snap/app/common/.cache/Pip"):
            for purpose in (g.CLEAR, g.OLD):
                with self.subTest(rel, purpose=purpose):
                    self.assertEqual(self.reason(self.path(rel), purpose) is None, IS_MAC)
        # Linux 上大小寫不同的 __PYCACHE__ 也不能跳過「在 git 專案裡」的檢查
        os.makedirs(self.path(".cache/pip/.git"))
        self.assertEqual(self.reason(self.path(".cache/pip/__PYCACHE__")) is None, IS_MAC)
        # 環境變數指到的位置一樣要完全相同
        with mock.patch.dict(os.environ, XDG_CACHE_HOME=self.path("xcache")):
            x = g.Guard(MountTable.load())
        self.assertTrue(x.is_known(self.path("xcache/pip")))
        self.assertEqual(x.is_known(self.path("xcache/PIP")), IS_MAC)
        self.assertEqual(x.is_known(self.path("XCACHE/pip")), IS_MAC)
        # 拒絕規則仍然不分大小寫
        for rel in (".cache/RCLONE", ".CACHE/uv", ".cache/JETBRAINS"):
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.TRASH), rel)

    def test_macos_aliases_of_the_same_place(self):
        for pre in ("/System/Volumes/Data", ""):
            self.assertIsNotNone(self.g.rule_reason(pre + self.home, g.TRASH))
            self.assertIsNotNone(self.g.rule_reason(pre + self.path("Documents"), g.CLEAR))
        self.assertIsNotNone(self.g.rule_reason("/private/var/db/x", g.OLD))

    def test_huggingface_token(self):
        for rel in (".cache/huggingface", ".cache/huggingface/token"):
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.TRASH), rel)

    def test_trash_itself_and_session(self):
        for rel in (".Trash", ".Trash/x", ".local/share/Trash", ".local/share/Trash/files", "PCCleanup", "PCCleanup/20260101-000000"):
            self.assertIsNotNone(self.g.rule_reason(self.path(rel), g.TRASH), rel)
        other = g.Guard(MountTable.load(), self.path(".cache/s"))
        self.assertIsNotNone(other.rule_reason(self.path(".cache/s"), g.CLEAR))
        self.assertIsNotNone(other.rule_reason(self.path(".cache/s/x"), g.CLEAR))

    def test_claude_temp_only_at_session_level(self):
        for p in ("/tmp/claude-1000", "/tmp/claude-1000/proj", "/private/tmp/claude-501/proj"):
            self.assertIsNotNone(self.g.rule_reason(p, g.CLEAR), p)
        self.assertIsNone(self.g.rule_reason("/tmp/claude-1000/proj/session", g.CLEAR))

    def test_path_form(self):
        for bad in ("", "relative/x", "~/x", "/a/../b", "/tmp/x/..", "/a\0b"):
            with self.subTest(bad), self.assertRaises(PccError):
                self.g.lexical(bad)
        self.assertEqual(self.g.lexical("//usr//./lib/"), "/usr/lib")

    def test_localized_user_dirs(self):
        self.file(".config/user-dirs.dirs", 0)
        with open(self.path(".config/user-dirs.dirs"), "w") as f:
            f.write('XDG_DOWNLOAD_DIR="$HOME/Téléchargements"\nXDG_MUSIC_DIR="/data/cache/songs"\nXDG_PUBLICSHARE_DIR="$HOME"\n')
        x = g.Guard(MountTable.load())
        self.assertIsNotNone(x.rule_reason(self.path("Téléchargements"), g.TRASH))
        self.assertIsNotNone(x.rule_reason("/data/cache/songs/x", g.CLEAR))
        self.assertIsNone(x.rule_reason(self.path(".cache/pip"), g.CLEAR))  # 設定成家目錄本身的項目要忽略


class RealFiles(Base):
    """需要真的檔案才能判斷的規則。"""

    def check(self, path, purpose=g.CLEAR, **kw):
        return g.Guard(MountTable.load()).check(path, purpose, **kw)

    def refused(self, path, purpose=g.CLEAR, **kw):
        with self.assertRaises(PccError) as cm:
            self.check(path, purpose, **kw)
        return str(cm.exception)

    def test_ok(self):
        self.file(".cache/pip/a")
        t = self.check(self.path(".cache/pip/"))
        self.assertEqual(t.path, self.path(".cache/pip"))

    def test_symlink_to_protected_folder(self):
        self.file("Documents/a.txt")
        self.file(".cache/pip/a")
        os.symlink(self.path("Documents"), self.path(".cache/yarn"))
        os.symlink(self.path("Documents"), self.path(".cache/pip/deep"))
        os.symlink("/usr", self.path(".cache/electron"))
        os.symlink(self.home, self.path(".cache/composer"))
        for rel in (".cache/yarn", ".cache/pip/deep", ".cache/electron", ".cache/composer", ".cache/composer/Documents"):
            self.refused(self.path(rel))
        # 垃圾桶：上層的連結也要解析
        self.refused(self.path(".cache/composer/Documents"), g.TRASH)
        self.refused(self.path(".cache/electron/bin"), g.TRASH)

    def test_folder_that_contains_refused_data(self):
        """目標本身可以，但裡面有不能重建的資料夾：上層也不行。大小寫不同也一樣。"""
        for rel, inner in ((".cache/go-build", "fuzz/x"), (".cache/ms-playwright", "mcp-chrome-ab/x"), (".cache/deno", "Location_Data/x"), (".var/app/org.x/cache/go-build", "fuzz/x"), ("snap/x/common/.cache/deno", "location_data/x")):
            with self.subTest(rel):
                self.file(f"{rel}/ok/a")
                self.check(self.path(rel), g.TRASH)
                self.file(f"{rel}/{inner}")
                for purpose in (g.CLEAR, g.OLD, g.TRASH):
                    self.refused(self.path(rel), purpose)
                self.assertIn("cannot be rebuilt", self.refused(self.path(rel), g.TRASH))

    def test_browser_profile_inside_or_around(self):
        """瀏覽器設定檔的特徵檔：不論在快取、暫存或下載資料夾，裡面有、本身是、或在它裡面，都拒絕。"""
        for mark in ("Local State", "Login Data", "key4.db", "logins.json", "LOGIN DATA"):
            with self.subTest(mark):
                name = "p" + secrets.token_hex(4)
                for rel in (f".cache/pip/{name}", f".cache/{name}", f"Downloads/{name}", f".var/app/org.x/cache/electron/{name}"):
                    self.file(f"{rel}/ok/a")
                    self.check(self.path(rel), g.TRASH)
                    self.file(f"{rel}/Default/{mark}")
                    self.assertIn("browser profile", self.refused(self.path(rel), g.TRASH))
                    self.assertIn("browser profile", self.refused(self.path(rel, "Default", mark), g.TRASH))
                for purpose in (g.CLEAR, g.OLD):
                    self.assertIn("browser profile", self.refused(self.path(".cache/pip"), purpose))
                    self.assertIn("browser profile", self.refused(self.path(".var/app/org.x/cache/electron"), purpose))
                # 設定檔裡面的資料夾，自己沒有特徵檔
                self.file(f".cache/pip/{name}/Default/Network/Cookies")
                self.file(f".cache/{name}/Default/Network/Cookies")
                self.assertIn("browser profile", self.refused(self.path(f".cache/pip/{name}/Default/Network")))
                self.assertIn("browser profile", self.refused(self.path(f".cache/{name}/Default/Network"), g.TRASH))

    def test_browser_profile_in_temp(self):
        top = os.path.join(self.tmp, "chrome")   # 測試的暫存資料夾就在系統暫存裡
        if not g._parts(top)[0] in ("tmp", "var"):
            self.skipTest("TMPDIR 不在系統暫存")
        os.makedirs(os.path.join(top, "Default", "Local Storage"))
        for purpose in (g.CLEAR, g.OLD, g.TRASH):
            self.check(top, purpose)
        open(os.path.join(top, "Local State"), "w").close()
        for purpose in (g.CLEAR, g.OLD, g.TRASH):
            self.assertIn("browser profile", self.refused(top, purpose))
            self.assertIn("browser profile", self.refused(os.path.join(top, "Default", "Local Storage"), purpose))

    def test_cache_next_to_a_profile_is_still_fine(self):
        """設定檔裡固定名稱的快取：旁邊本來就有 Login Data，不能因此拒絕。"""
        self.file(".config/google-chrome/Local State")
        self.file(".config/google-chrome/Default/Login Data")
        self.file(".config/google-chrome/Default/Code Cache/js/a")
        self.check(self.path(".config/google-chrome/Default/Code Cache"))
        self.refused(self.path(".config/google-chrome/Default"), g.TRASH)

    def test_unfinished_check_is_a_refusal(self):
        """裡面沒有看完就不能說沒有設定檔：時間到、讀不到都拒絕。"""
        self.file(".cache/pip/a/b")
        with mock.patch("pcclib.guard.CHECK_SECONDS", -1):
            for purpose in (g.CLEAR, g.OLD, g.TRASH):
                self.assertIn("could not be checked completely", self.refused(self.path(".cache/pip"), purpose))
        os.chmod(self.path(".cache/pip/a"), 0)
        self.addCleanup(os.chmod, self.path(".cache/pip/a"), 0o700)
        self.assertIn("could not be checked completely", self.refused(self.path(".cache/pip")))

    def test_installer_files_are_not_sync_folders(self):
        for n in ("dropbox_2025_amd64.deb", "OneDrive.pkg", "GoogleDrive.dmg", "nextcloud-3.AppImage", "Dropbox 210.dmg"):
            self.file("Downloads/" + n)
            self.assertEqual(self.check(self.path("Downloads", n), g.TRASH).is_dir, False)
        self.file("Downloads/dropbox_old/a")
        os.symlink(self.path("Downloads/dropbox_old"), self.path("Downloads/OneDrive-Work"))
        for n in ("dropbox_old", "dropbox_old/a", "OneDrive-Work"):
            self.assertIn("cloud sync", self.refused(self.path("Downloads", n), g.TRASH))

    def test_moved_personal_folder(self):
        """~/Downloads 是連到別處的連結時，那個實際位置也受保護。"""
        real = os.path.join(self.tmp, "cache-disk")
        os.mkdir(real)
        os.symlink(real, self.path("Downloads"))
        self.assertIn("same location", self.refused(real))
        os.mkdir(os.path.join(real, "sub"))
        self.assertIn("inside a protected", self.refused(os.path.join(real, "sub")))

    def test_clear_needs_a_known_cache(self):
        """check() 真的有套用白名單。"""
        for rel in ("projects/src/cache", ".config/nvim/lua/cache", "research/DerivedData", "data"):
            self.file(rel + "/a")
            for purpose in (g.CLEAR, g.OLD):
                self.assertIn("known cache", self.refused(self.path(rel), purpose))
        self.file("tagged/CACHEDIR.TAG")
        self.assertIn("known cache", self.refused(self.path("tagged")))

    def test_rules_apply_to_the_real_location(self):
        """連結指到工具自己管理的位置：只有對實際位置再跑一次字串規則才擋得到。"""
        self.file(".cache/uv/a")
        os.symlink(self.path(".cache/uv"), self.path(".cache/yarn"))
        self.assertIn("uv cache clean", self.refused(self.path(".cache/yarn")))
        # 單一檔案：上層是連結，實際在不能重建的位置
        self.file(".cache/rclone/vfs/a")
        os.makedirs(self.path("Downloads"))
        os.symlink(self.path(".cache/rclone/vfs"), self.path("Downloads/r"))
        self.assertIn("uploaded", self.refused(self.path("Downloads/r/a"), g.TRASH))

    @unittest.skipUnless(IS_LINUX, "Linux 才有 bind mount")
    def test_rules_apply_to_mount_aliases(self):
        """~/.cache/m 其實是 ~/.cache/uv 的 bind mount。"""
        self.file(".cache/pip/x/a")
        t = MountTable([*MountTable.load().mounts, Mount(self.home, "ext4", dev="9:9", root="/"), Mount(self.path(".cache/pip"), "ext4", dev="9:9", root="/.cache/uv")])
        with self.assertRaises(PccError) as cm:
            g.Guard(t).check(self.path(".cache/pip/x"), g.CLEAR)
        self.assertIn("uv cache clean", str(cm.exception))

    def test_other_device_than_parent(self):
        """子磁碟區不一定出現在掛載表裡，但裝置編號和上層不同。"""
        self.file(".cache/pip/a")
        p, real = self.path(".cache/pip"), os.lstat

        class Fake:
            def __init__(self, st):
                self.st = st

            def __getattr__(self, n):
                return self.st.st_dev + 1 if n == "st_dev" else getattr(self.st, n)

        with mock.patch("os.lstat", lambda x, *a, **k: Fake(real(x)) if x == p else real(x, *a, **k)):
            self.assertIn("not on the same file system as its parent", self.refused(p))

    def test_inside_a_git_repository(self):
        """~/.cache 或它的上層是 git 專案：可能是有版本管理的檔案，只有 __pycache__ 這類可以。"""
        self.file(".cache/.git/HEAD")
        self.file(".cache/pip/a")
        self.file(".cache/dot/x/__pycache__/a.pyc")
        self.assertIn("git repository", self.refused(self.path(".cache/pip")))
        self.check(self.path(".cache/dot/x/__pycache__"))

    def test_trash_recognizes_dev_artifacts(self):
        self.file("code/app/package.json")
        self.file("code/app/node_modules/a/i.js")
        self.file("code/lib/Cargo.toml")
        self.file("code/lib/target/x")
        self.file("code/py/env/pyvenv.cfg")
        self.file(".venvs/a/pyvenv.cfg")
        for rel in ("code/app/node_modules", "code/lib/target", "code/py/env", ".venvs/a"):
            self.check(self.path(rel), g.TRASH)
            self.refused(self.path(rel), g.CLEAR)
        # 名稱像產物，但旁邊沒有專案檔；或是在程式資料裡（pipx 安裝的程式）
        self.file("code/other/target/x")
        self.file(".local/share/pipx/venvs/tool/pyvenv.cfg")
        for rel in ("code/other/target", "code/app", ".local/share/pipx/venvs/tool"):
            self.refused(self.path(rel), g.TRASH)

    def test_renamed_sync_folder_is_recognized(self):
        """使用者自己取名的同步資料夾：看同步程式留下的檔案。"""
        for i, mark in enumerate((".stfolder/x", ".dropbox.cache/x", ".sync_0123456789ab.db", "._sync_0123456789ab.db", ".owncloudsync.log")):
            base = f"Documents/team{i}"
            self.file(f"{base}/{mark}")
            self.file(f"{base}/sub/report.txt")
            self.assertIn("cloud sync", self.refused(self.path(base, "sub/report.txt"), g.TRASH))
            self.assertIn("cloud sync", self.refused(self.path(base), g.TRASH))
        self.file("Documents/outer/a")
        os.rename(self.path("Documents/team0"), self.path("Documents/outer/inner"))
        self.assertIn("contains a cloud sync", self.refused(self.path("Documents/outer"), g.TRASH, allow_git=True))

    def test_linked_sync_folder(self):
        """~/Dropbox 是連到別處的連結時，實際位置底下也要擋。"""
        os.makedirs(self.path("Documents/store/sub"))
        os.symlink(self.path("Documents/store"), self.path("Dropbox"))
        self.assertIn("inside a protected", self.refused(self.path("Documents/store/sub"), g.TRASH))

    def test_linked_app_data(self):
        """~/.config 連到別處：那裡也照 ~/.config 的規則；~/.cache 連到名稱是 cache 的地方仍可清。"""
        self.file("Documents/cfg/google-chrome/Default/Bookmarks")
        os.symlink(self.path("Documents/cfg"), self.path(".config"))
        self.assertIn("browser", self.refused(self.path("Documents/cfg/google-chrome"), g.TRASH))
        self.file("disk/my-cache/pip/a")
        os.symlink(self.path("disk/my-cache"), self.path(".cache"))
        self.assertEqual(self.check(self.path(".cache/pip")).path, self.path("disk/my-cache/pip"))

    def test_icloud_desktop_and_documents(self):
        self.file("Documents/a.txt")
        self.file("Downloads/a.txt")
        with mock.patch("pcclib.guard.IS_MAC", True), mock.patch("pcclib.guard.Runner") as runner:
            run = runner.return_value.run
            run.return_value.out = "1\n"
            self.assertIn("iCloud", self.refused(self.path("Documents/a.txt"), g.TRASH))
            self.assertEqual(self.check(self.path("Downloads/a.txt"), g.TRASH).notes, [])
            run.return_value.out = ""  # 看不出來：可以處理，但要提醒
            self.assertIn("iCloud", self.check(self.path("Documents/a.txt"), g.TRASH).notes[0])
            os.makedirs(self.path("Library/Mobile Documents/com~apple~CloudDocs/Documents"))
            self.assertIn("iCloud", self.refused(self.path("Documents/a.txt"), g.TRASH))

    def test_not_a_folder_or_missing(self):
        self.file(".cache/pip")
        self.assertIn("Not a folder", self.refused(self.path(".cache/pip")))
        self.assertIn("Not found", self.refused(self.path(".cache/yarn")))

    def test_other_owner(self):
        self.file(".cache/pip/a")
        x = g.Guard(MountTable.load())
        x.uid += 1
        with self.assertRaises(PccError) as cm:
            x.check(self.path(".cache/pip"), g.CLEAR)
        self.assertIn("not owned", str(cm.exception))

    def test_git_repositories(self):
        self.file(".cache/repo/.git/config")
        self.file(".cache/wt/a")
        self.file(".cache/wt/.git", 10)  # worktree：.git 是檔案
        self.file(".cache/bare/HEAD")
        os.makedirs(self.path(".cache/bare/objects"))
        os.makedirs(self.path(".cache/bare/refs"))
        for rel in (".cache/repo", ".cache/wt", ".cache/bare"):
            for purpose in (g.CLEAR, g.TRASH):
                self.assertIn("git", self.refused(self.path(rel), purpose, allow_git=True))
        os.makedirs(self.path(".cache/repo/.git/cache"))
        self.assertIn(".git", self.refused(self.path(".cache/repo/.git/cache"), g.TRASH))
        self.file(".cache/pip/x/.git/config")
        self.assertIn("--allow-git-repos", self.refused(self.path(".cache/pip")))
        self.assertEqual(self.check(self.path(".cache/pip"), allow_git=True).git_repos, [self.path(".cache/pip/x")])

    def test_mount_points(self):
        self.file(".cache/pip/inner/a")
        real = MountTable.load()
        for point in (self.path(".cache/pip"), self.path(".cache/pip/inner")):
            t = MountTable([*real.mounts, Mount(point, real.find("/").fstype, options=real.find("/").options)])
            with self.assertRaises(PccError) as cm:
                g.Guard(t).check(self.path(".cache/pip"), g.CLEAR)
            self.assertIn("mount point", str(cm.exception))

    def test_network_file_system_is_not_touched(self):
        self.file(".cache/pip/inner/a")
        t = MountTable([*MountTable.load().mounts, Mount(self.path(".cache/pip"), "nfs4", options="rw")])
        with mock.patch("os.lstat", side_effect=lambda p, _f=os.lstat: self.fail(p) if p.startswith(self.path(".cache/pip")) else _f(p)), self.assertRaises(PccError) as cm:
            g.Guard(t).check(self.path(".cache/pip/inner"), g.CLEAR)
        self.assertIn("local file system", str(cm.exception))

    @unittest.skipUnless(IS_LINUX, "Linux 才有 mountinfo")
    def test_bind_mount_alias_of_system_folder(self):
        """/mnt/x 其實是 /etc 的 bind mount：換算回原本的位置後要拒絕。"""
        t = MountTable(parse_mountinfo("1 0 8:1 / / rw - ext4 /dev/a rw\n2 1 8:1 /home/u/Documents /data rw - ext4 /dev/a rw\n"))
        self.assertIn("/home/u/Documents/cache", t.aliases("/data/cache"))

    @unittest.skipUnless(IS_MAC, "只在不分大小寫的 macOS 磁碟上有意義")
    def test_case_insensitive_disk(self):
        os.mkdir(self.path("Documents"))
        for name in ("DOCUMENTS", "documents"):
            self.refused(self.path(name), g.TRASH)

    def test_home_from_account_is_protected_even_if_HOME_is_changed(self):
        with mock.patch.dict(os.environ, HOME=self.tmp):
            self.assertIsNotNone(g.Guard(MountTable.load()).rule_reason(self.home, g.TRASH))


if __name__ == "__main__":
    unittest.main()
