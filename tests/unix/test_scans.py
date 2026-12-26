"""掃描、報告與語言。家目錄是假的；系統層的掃描會讀取執行測試的機器（唯讀）。"""
from __future__ import annotations

import json
import os
import re
import time
import unittest
from html.parser import HTMLParser
from unittest import mock

from helper import IS_LINUX, IS_MAC, Base

from pcclib import common, docker, health, report, scan_dev, scan_memory, scan_startup, scan_system
from pcclib.ctx import Ctx
from pcclib.fsutil import MountTable
from pcclib.procs import Proc
from pcclib.runcmd import CmdResult

SCANS = {"scan-overview": "overview.json", "scan-cleanup-targets": "cleanup-targets.json", "scan-dev-artifacts": "dev-artifacts.json", "scan-system-items": "system-items.json",
         "scan-startup": "startup.json", "scan-memory": "memory.json", "health-check": "health.json"}
CACHE = "Library/Caches" if IS_MAC else ".cache"


class ReadOnly(Base):
    def fill(self):
        self.file(".cache/pip/x" if IS_LINUX else "Library/Caches/pip/x", 3 << 20)
        self.file(".npm/_cacache/x", 1 << 20)
        self.file(f"{CACHE}/some app/x\ny", 60 << 20)
        self.file("code/app/package.json", 10)
        self.file("code/app/package-lock.json", 10)
        self.file("code/app/node_modules/a/i.js", 12 << 20)
        self.file("code/app/.git/HEAD", 10)
        self.file("code/lib/Cargo.toml", 10)
        self.file("code/lib/target/debug/x", 11 << 20)
        self.file("code/py/env/pyvenv.cfg", 10)
        self.file("code/py/env/lib/x", 11 << 20)
        self.file("code/plain/build/keep", 30 << 20)
        self.file("Downloads/old.iso", 5 << 20)
        os.symlink("/usr", self.path("code/link"))

    @mock.patch("pcclib.scan_dev.claude_temp_roots", return_value=[])
    def test_every_scan_leaves_home_unchanged(self, _roots):
        self.fill()
        s = self.session()
        before = {k: v for k, v in self.tree().items() if not k.startswith(s)}
        for lang in ("en", "zh-TW"):
            for name, file in SCANS.items():
                extra = ["--sample-seconds", "1"] if name == "health-check" else []
                with self.subTest(name, lang=lang):
                    code, out, err = self.cmd(name, "--lang", lang, *extra)
                    self.assertEqual((code, err), (0, ""))
                    self.assertEqual(bool(re.search("[\u4e00-\u9fff]", out)), lang == "zh-TW", out)
                    self.assertIn("collectedAt", self.load(file))
        code, _, _ = self.cmd("scan-large-items", "--roots", self.home, "--min-size-mb", "10")
        self.assertEqual(code, 0)
        self.assertEqual({k: v for k, v in self.tree().items() if not k.startswith(s)}, before)
        self.assertEqual(self.actions(), [])

        t = {x["Id"]: x for x in self.load("cleanup-targets.json")["targets"]}
        self.assertEqual((t["pip"]["Action"], t["pip"]["Risk"]), ("clear-folder", "A"))
        self.assertGreaterEqual(t["pip"]["Bytes"], 3 << 20)
        self.assertEqual(t["npm"]["Action"], "manual")
        other = t[f"other:{CACHE}/some app"]
        self.assertEqual((other["Risk"], other["Action"]), ("B", "trash"))
        self.assertRegex(other["Method"], "not a known cache|不認得這個快取")

        d = {x["Path"]: x for x in self.load("dev-artifacts.json")["items"]}
        self.assertEqual(set(d), {self.path("code/app/node_modules"), self.path("code/lib/target"), self.path("code/py/env")})
        nm = d[self.path("code/app/node_modules")]
        self.assertEqual((nm["Risk"], nm["InGitRepo"], nm["InUse"]), ("A", True, True))  # 剛寫入，視為使用中
        self.assertEqual(d[self.path("code/py/env")]["Risk"], "B")

        big = self.load("large-items.json")
        self.assertEqual(big["rootTotals"][0]["Truncated"], False)
        self.assertIn(self.path("code/plain/build/keep"), [x["Path"] for x in big["largeFiles"]])

        code, out, _ = self.cmd("build-report")
        self.assertEqual(code, 0)

    def test_cache_location_from_environment(self):
        self.file("elsewhere/pip-cache/x", 1 << 20)
        self.file("elsewhere/hub/x", 1 << 20)
        with mock.patch.dict(os.environ, PIP_CACHE_DIR=self.path("elsewhere/pip-cache"), HF_HUB_CACHE=self.path("elsewhere/hub"), UV_CACHE_DIR="relative/ignored"):
            self.cmd("scan-cleanup-targets")
        t = {x["Id"]: x for x in self.load("cleanup-targets.json")["targets"]}
        self.assertEqual(t["pip"]["Path"], self.path("elsewhere/pip-cache"))
        # 清理子命令不接受這種位置，所以掃描要標成 manual，不能說可以用 clear-folder
        self.assertEqual((t["pip"]["Action"], t["hf-hub"]["Action"]), ("manual", "manual"))
        self.assertIn("cache", t["hf-hub"]["ActionReason"])

    def test_cache_setting_that_points_to_personal_files(self):
        """PIP_CACHE_DIR、UV_CACHE_DIR 指到個人資料夾：不能標成 A，也不能叫人執行清除指令。"""
        self.file("Documents/thesis.docx", 1 << 20)
        with mock.patch.dict(os.environ, PIP_CACHE_DIR=self.path("Documents"), UV_CACHE_DIR=self.path("Downloads/uv"), YARN_CACHE_FOLDER=self.home):
            self.file("Downloads/uv/x", 1 << 20)
            self.cmd("scan-cleanup-targets")
        t = {x["Id"]: x for x in self.load("cleanup-targets.json")["targets"]}
        for i in ("pip", "uv", "yarn"):
            self.assertEqual((t[i]["Risk"], t[i]["Action"], t[i]["ReclaimableBytes"]), ("B", "manual", 0), i)
            self.assertIn("unusual setting", t[i]["Method"])
            self.assertNotIn("purge", t[i]["Method"])

    def test_cache_that_cannot_be_rebuilt_is_not_recommended(self):
        self.file(".cache/rclone/vfs/r/a", 60 << 20)
        self.cmd("scan-cleanup-targets")
        r = next(x for x in self.load("cleanup-targets.json")["targets"] if x["Path"] == self.path(".cache/rclone"))
        self.assertEqual(r["Action"], "manual")
        self.assertIn("uploaded", r["Method"])
        self.assertNotIn("clear-folder", r["Method"])

    def test_persistent_browser_profile_is_not_recommended(self):
        """自動化工具的瀏覽器設定檔、或任何裡面有設定檔特徵的快取：只能是 manual。"""
        for rel in (".cache/chrome-devtools-mcp/chrome-profile/Default/Cookies", f"{CACHE}/ms-playwright-mcp/mcp-chrome-ab/Default/x", f"{CACHE}/pip/odd/Login Data", f"{CACHE}/my-bot/profile/Local State"):
            self.file(rel, 1 << 20)
        self.cmd("scan-cleanup-targets", "--min-size-mb", "0")
        t = {x["Path"]: x for x in self.load("cleanup-targets.json")["targets"]}
        for rel in (".cache/chrome-devtools-mcp", f"{CACHE}/ms-playwright-mcp", f"{CACHE}/pip", f"{CACHE}/my-bot"):
            r = t[self.path(rel)]
            self.assertEqual(r["Action"], "manual", rel)
            self.assertRegex(r["ActionReason"], "browser profile", rel)
        self.assertNotIn("trash", t[self.path(f"{CACHE}/my-bot")]["Method"])

    def test_cache_with_git_repositories_is_noted(self):
        """裡面有 git 專案（例如 ~/.cache/yay）：清理要加 --allow-git-repos，掃描要先說。"""
        for rel in (f"{CACHE}/yay/pkg", f"{CACHE}/pip/src"):
            self.file(rel + "/.git/HEAD", 1 << 20)
        self.cmd("scan-cleanup-targets", "--min-size-mb", "0")
        t = {x["Path"]: x for x in self.load("cleanup-targets.json")["targets"]}
        with mock.patch("pcclib.delete.list_procs", return_value=[]):
            for rel, action in ((f"{CACHE}/yay", "trash"), (f"{CACHE}/pip", "clear-folder")):
                r = t[self.path(rel)]
                self.assertEqual((r["Action"], r["Risk"], len(r["GitRepos"])), (action, "B", 1))
                self.assertIn("--allow-git-repos", r["Method"])
                self.assertEqual(self.cmd(action, "--path", r["Path"])[0], 2)
                self.assertEqual(self.cmd(action, "--path", r["Path"], "--allow-git-repos")[0], 0)

    @unittest.skipUnless(IS_LINUX, "Linux 才有 Flatpak 與 snap")
    def test_flatpak_and_snap_caches_are_listed_one_by_one(self):
        for rel in (".var/app/org.mozilla.firefox/cache/mozilla/firefox/a/cache2/x", ".var/app/com.jetbrains.X/cache/JetBrains/Idea/LocalHistory/x", "snap/tool/common/.cache/thing/x", "snap/tool/7/.cache/pip/x"):
            self.file(rel, 1 << 20)
        self.cmd("scan-cleanup-targets", "--min-size-mb", "0")
        t = {x["Path"]: x["Action"] for x in self.load("cleanup-targets.json")["targets"]}
        self.assertEqual({k[len(self.home) + 1:]: v for k, v in t.items()}, {
            ".var/app/org.mozilla.firefox/cache/mozilla/firefox": "clear-folder", ".var/app/com.jetbrains.X/cache/JetBrains": "manual", "snap/tool/common/.cache/thing": "trash", "snap/tool/7/.cache/pip": "clear-folder"})

    def test_pending_is_only_resolved_by_its_own_result(self):
        """一筆結果只抵銷最近的一筆 pending；skipped 不是搬移的結果。"""
        def names(*results, target="t"):
            acts = [{"action": "a", "target": target, "command": "c", "result": r, "n": i} for i, r in enumerate(results)]
            return [(a["n"], a["result"]) for a in report.drop_resolved(acts)]
        self.assertEqual(names("pending", "done"), [(1, "done")])
        self.assertEqual(names("pending", "skipped"), [(0, "pending"), (1, "skipped")])
        self.assertEqual(names("pending", "pending", "done"), [(0, "pending"), (2, "done")])
        self.assertEqual(names("pending", "failed", "pending"), [(1, "failed"), (2, "pending")])
        self.assertEqual(names("pending", "skipped", "pending", "partial"), [(0, "pending"), (1, "skipped"), (3, "partial")])

    def test_trash_suggestions_match_the_guard(self):
        """只有 trash 會接受的項目，Method 才叫使用者用 trash。"""
        self.fill()
        self.file("VMs/disk.iso", 5 << 20)
        self.cmd("scan-dev-artifacts", "--min-image-mb", "1", "--min-item-mb", "1")
        items = self.load("dev-artifacts.json")["items"]
        said = {i["Path"] for i in items if "trash" in i["Method"] and "not handled" not in i["Method"]}
        self.assertIn(self.path("code/app/node_modules"), said)
        self.assertIn(self.path("Downloads/old.iso"), said)
        self.assertNotIn(self.path("VMs/disk.iso"), said)
        with mock.patch("pcclib.delete.list_procs", return_value=[]):
            for i in items:
                if i["Kind"] != "rust-target" and i["Kind"] != "claude-session":
                    self.assertEqual(self.cmd("trash", "--allow-git-repos", "--path", i["Path"])[0], 0 if i["Path"] in said else 2, i["Path"])

    def test_scan_action_matches_cleaner(self):
        """掃描說可以用 clear-folder 的位置，clear-folder 試跑一定接受。"""
        self.fill()
        self.file(".config/google-chrome/Default/Bookmarks")
        self.file(f"{CACHE}/{'Google/Chrome' if IS_MAC else 'google-chrome'}/Default/Cache/x")
        self.cmd("scan-cleanup-targets", "--min-size-mb", "0")
        rows = [t for t in self.load("cleanup-targets.json")["targets"] if t["Action"] != "manual"]
        self.assertGreaterEqual(len(rows), 3)
        with mock.patch("pcclib.delete.list_procs", return_value=[]):
            for t in rows:
                code, out, err = self.cmd(t["Action"], "--path", t["Path"])
                self.assertEqual(code, 0, (t["Path"], out, err))

    def test_large_items_time_limit(self):
        self.fill()
        with mock.patch("pcclib.fsutil.time.monotonic", side_effect=lambda n=iter(range(0, 10**9, 1000)): next(n)):
            self.assertEqual(self.cmd("scan-large-items", "--roots", self.home)[0], 0)
        self.assertTrue(self.load("large-items.json")["rootTotals"][0]["Truncated"])

    def test_measure_free(self):
        code, out, _ = self.run_cli("measure-free")
        self.assertEqual(code, 0)
        drive, free, text = out.splitlines()[0].split("\t")
        self.assertEqual(drive, "/")
        self.assertGreater(int(free), 0)


class Dev(Base):
    def test_rules(self):
        m = lambda n, sib, kids=(): (scan_dev.match(n, set(sib), set(kids), scan_dev._rules()) or (None, None))[:2]  # noqa: E731
        self.assertEqual(m("node_modules", ["package.json", "yarn.lock"]), ("node-modules", "A"))
        self.assertEqual(m("node_modules", ["package.json"]), ("node-modules", "B"))
        self.assertEqual(m("node_modules", []), (None, None))
        self.assertEqual(m("target", ["Cargo.toml"]), ("rust-target", "A"))
        self.assertEqual(m("target", []), (None, None))
        self.assertEqual(m("bin", ["App.csproj"]), ("project-artifact", "B"))
        self.assertEqual(m("bin", ["Makefile"]), (None, None))
        self.assertEqual(m("anything", [], ["pyvenv.cfg"]), ("python-venv", "B"))
        self.assertEqual(m("anything", [], ["CACHEDIR.TAG"]), ("tagged-cache", "B"))

    def test_claude_sessions(self):
        sid = "01234567-89ab-cdef-0123-456789abcdef"
        base = os.path.join(self.tmp, "cc")
        root = os.path.join(base, f"claude-{os.getuid()}")
        p = os.path.join(root, "-proj", sid)
        os.makedirs(os.path.join(p, "repo", ".git"))
        with open(os.path.join(p, "x"), "wb") as f:
            f.write(b"x" * (11 << 20))
        os.makedirs(os.path.join(root, "-proj", "not-a-session"))
        with mock.patch("pcclib.scan_dev.claude_temp_roots", return_value=[root]):
            self.cmd("scan-dev-artifacts")
        it, = self.load("dev-artifacts.json")["items"]
        self.assertEqual((it["Kind"], it["Risk"], it["Path"], it["InUse"]), ("claude-session", "B", p, True))
        self.assertEqual(it["Extra"]["containsGitRepos"], [os.path.join(p, "repo")])

    def test_project_files_are_not_opened(self):
        """只看名稱與大小：掃描期間不開啟專案裡的檔案。"""
        self.file("code/app/package.json", 10)
        self.file("code/app/node_modules/x", 11 << 20)
        opened, real = [], open
        with mock.patch("builtins.open", lambda f, *a, **k: (opened.append(str(f)), real(f, *a, **k))[1]):
            self.cmd("scan-dev-artifacts")
        self.assertEqual([p for p in opened if "/code/" in p], [])


class System(Base):
    def test_no_sudo_is_ever_run(self):
        """整個套件裡，sudo 只出現在給使用者看的文字，不會出現在執行外部指令的參數。"""
        import pcclib
        ran = []
        real = __import__("subprocess").Popen

        def spy(argv, *a, **kw):
            ran.append(argv)
            self.assertFalse(kw.get("shell"))
            return real(argv, *a, **kw)

        with mock.patch("subprocess.Popen", side_effect=spy):
            for name in SCANS:
                self.cmd(name, *(["--sample-seconds", "0"] if name == "health-check" else []))
        for argv in ran:
            self.assertTrue(argv[0].startswith("/"), argv)
            self.assertNotIn("sudo", argv)
        d = os.path.dirname(pcclib.__file__)
        for n in os.listdir(d):
            if n.endswith(".py"):
                with open(os.path.join(d, n), encoding="utf-8") as f:
                    self.assertNotRegex(f.read(), r"""\[\s*["'](?:/usr/bin/)?sudo|os\.system|shell=True""", n)

    def test_old_kernels(self):
        for v in ("6.8.0-9-generic", "6.8.0-31-generic", "6.8.0-100-generic"):
            self.file(f"boot/vmlinuz-{v}", 10)
        self.file("boot/initrd.img-6.8.0-9-generic", 10)
        self.assertEqual(scan_system.old_kernels("6.8.0-31-generic", self.path("boot")), ["6.8.0-9-generic"])
        self.assertEqual(scan_system.old_kernels("x", self.path("none")), [])

    def test_snapshots(self):
        t = "Snapshots for disk /:\ncom.apple.TimeMachine.2026-01-02-030405.local\ncom.apple.TimeMachine.2026-01-02-040405.local\n"
        self.assertEqual(len(scan_system.parse_snapshots(t)), 2)

    def test_docker_never_contacts_remote_or_starts_it(self):
        ctx = Ctx()
        calls = []

        def run(argv, **kw):
            calls.append(argv)
            return CmdResult(0, "unix:///var/run/docker.sock\n" if "context" in argv else "Images\t1GB\t1GB (100%)\n")

        ctx.runner = mock.Mock(find=lambda n: "/usr/bin/docker", run=run)
        ctx.procs = []
        for host in ("tcp://1.2.3.4:2375", "ssh://u@h", "http://x"):
            with mock.patch.dict(os.environ, DOCKER_HOST=host):
                self.assertEqual(docker.docker_usage(ctx)[0], "remote")
        self.assertEqual(calls, [])
        with mock.patch.dict(os.environ, DOCKER_HOST="unix://" + self.path("none.sock")):
            self.assertEqual(docker.docker_usage(ctx)[0], "not-run")
        self.assertEqual(calls, [])
        import socket
        s = socket.socket(socket.AF_UNIX)
        self.addCleanup(s.close)
        old = os.getcwd()
        os.chdir(self.tmp)  # macOS 的 socket 路徑長度有限制
        self.addCleanup(os.chdir, old)
        s.bind("d.sock")
        with mock.patch.dict(os.environ, DOCKER_HOST="unix://" + os.path.join(self.tmp, "d.sock")):
            self.assertEqual(docker.docker_usage(ctx), ("ok", [{"Type": "Images", "Size": "1GB", "Reclaimable": "1GB (100%)"}]))
        ctx.runner = mock.Mock(find=lambda n: None)
        self.assertEqual(docker.docker_usage(ctx)[0], "not-installed")

    def test_startup_parsers(self):
        e = scan_startup.parse_desktop("[Desktop Entry]\nName=A\nExec=a --token x\n[Desktop Action b]\nExec=bad\n")
        self.assertEqual(e, {"Name": "A", "Exec": "a --token x"})
        self.assertEqual(scan_startup.parse_crontab("# c\nMAILTO=x\n@reboot /a\n*/5 * * * 1-5 b c\n"), [("@reboot", "/a"), ("*/5 * * * 1-5", "b c")])

    @unittest.skipUnless(IS_LINUX, "XDG autostart")
    def test_autostart(self):
        self.file(".config/autostart/a.desktop", 0)
        with open(self.path(".config/autostart/a.desktop"), "w") as f:
            f.write("[Desktop Entry]\nName=My App\nExec=/x/app --password hunter2pw\nHidden=true\n")
        self.cmd("scan-startup")
        s = next(x for x in self.load("startup.json")["startup"] if x["Name"] == "My App")
        self.assertEqual((s["State"], s["Command"]), ("disabled", "/x/app --password ***"))

    @unittest.skipUnless(IS_MAC, "LaunchAgents")
    def test_launch_agents(self):
        import plistlib
        self.file("Library/LaunchAgents/a.plist", 0)
        with open(self.path("Library/LaunchAgents/a.plist"), "wb") as f:
            plistlib.dump({"Label": "com.example.a", "ProgramArguments": ["/x/a", "--token", "tok 12345"], "RunAtLoad": True, "StartInterval": 60}, f)
        self.file("Library/LaunchAgents/bad.plist", 50)
        self.cmd("scan-startup")
        d = self.load("startup.json")
        s = {x["Name"]: x for x in d["startup"]}
        self.assertEqual((s["com.example.a"]["State"], s["com.example.a"]["Command"]), ("enabled", "/x/a --token ***"))
        self.assertEqual(s["bad.plist"]["State"], "unreadable")
        self.assertIn("com.example.a", [t["Name"] for t in d["scheduledTasks"]])

    def test_memory_analysis(self):
        uid, now = os.getuid(), time.time()
        a = [Proc(1, 0, 0, "systemd", start=1), Proc(10, 1, uid, "chrome", start=2, private=3 << 30, rss=4 << 30), Proc(11, 10, uid, "chrome", start=3, private=1 << 30),
             Proc(20, 1, uid, "node", cmd=["node", "s.js", "--token", "tokval123"], start=now - 9999, private=200 << 20), Proc(21, 20, uid, "esbuild", start=now - 9000, private=50 << 20)]
        apps = scan_memory.group_apps(a)
        self.assertEqual((apps[0]["Label"], apps[0]["Processes"], apps[0]["PrivateBytes"]), ("chrome", 2, 4 << 30))
        o = scan_memory.find_orphans(a, now)
        self.assertEqual([(x["Pid"], x["SubtreePrivateBytes"], x["Command"]) for x in o], [(20, 250 << 20, "node s.js --token ***")])
        b = [Proc(10, 1, uid, "chrome", start=2, private=(3 << 30) + (100 << 20))]
        self.assertEqual(scan_memory.find_growing(a, b, 60)[0]["PrivateMBPerMin"], 100)
        s = {"ramTotalBytes": 8 << 30, "ramAvailableBytes": 300 << 20, "swapTotalBytes": 4 << 30, "swapUsedBytes": 3 << 30}
        self.assertEqual([f["Id"] for f in scan_memory.make_findings(s, apps, o, [])], ["ram-low", "swap-high", "top-app", "orphans"])

    def test_health_parsers(self):
        self.assertEqual(health.parse_top_cpu("CPU usage: 1.0% user, 2.0% sys, 97% idle\nx\nCPU usage: 10.5% user, 5.25% sys, 84% idle\n"), (10.5, 5.25))
        if IS_LINUX:
            for n, v in (("energy_full", "40000000"), ("energy_full_design", "50000000"), ("cycle_count", "321")):
                self.file(f"ps/BAT0/{n}", 0)
                with open(self.path(f"ps/BAT0/{n}"), "w") as f:
                    f.write(v + "\n")
            self.assertEqual(health.battery(Ctx(), self.path("ps")), {"designMWh": 50000, "fullChargeMWh": 40000, "healthPercent": 80.0, "cycleCount": 321})


class Tags(HTMLParser):
    def __init__(self):
        super().__init__()
        self.tags, self.attrs, self.text = [], [], ""

    def handle_starttag(self, tag, attrs):
        self.tags.append(tag)
        self.attrs += attrs

    def handle_data(self, data):
        self.text += data


class Report(Base):
    EVIL = """"><script>alert(1)</script><img src=x onerror='a'>&amp;"""

    def poison(self, v):
        """把 JSON 裡的每個字串都換成惡意內容。"""
        if isinstance(v, dict):
            return {k: self.poison(x) for k, x in v.items()}
        if isinstance(v, list):
            return [self.poison(x) for x in v]
        return self.EVIL if isinstance(v, str) else v

    def html(self) -> str:
        with open(os.path.join(self.session(), "report.html"), encoding="utf-8") as f:
            return f.read()

    def test_huge_numbers(self):
        """紀錄被改過、數字大到超出範圍時，報告仍然產生得出來。"""
        s = self.session()
        big = 10 ** 4000
        self.cmd("log-action", "--category", "c", "--action", "a", "--bytes-freed", str(big))
        for name, d in (("baseline", {"drives": [{"Drive": "/", "FreeBytes": big}]}), ("cleanup-targets", {"targets": [{"Name": "x", "Bytes": big}], "recycleBin": {"Count": big, "Bytes": big}}),
                        ("memory", {"system": {"swapUsedBytes": big}, "apps": [{"PrivateBytes": big}]})):
            common.save_json(s, name + ".json", d)
        code, _, err = self.cmd("build-report")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("Total freed", self.html())

    def test_pending_is_listed_only_when_unresolved(self):
        for result, target in (("pending", "/moved"), ("done", "/moved"), ("pending", "/lost")):
            self.cmd("log-action", "--category", "c", "--action", "Move", "--target", target, "--command", "x", "--result", result)
        self.cmd("build-report")
        page = self.html()
        self.assertEqual((page.count("/moved"), page.count("/lost")), (1, 1))

    def test_everything_is_escaped(self):
        self.file("code/lib/Cargo.toml", 10)
        self.file("code/lib/target/x", 11 << 20)
        self.file(f"{CACHE}/pip/x", 1 << 20)
        s = self.session()
        for name in SCANS:
            self.cmd(name)
        self.cmd("scan-large-items", "--roots", self.home, "--min-size-mb", "1")
        for n in os.listdir(s):
            if n.endswith(".json"):
                with open(os.path.join(s, n), encoding="utf-8") as f:
                    d = self.poison(json.load(f))
                if n == "memory.json":
                    d["orphans"] = [{"Name": self.EVIL, "Pid": self.EVIL, "Start": self.EVIL, "SubtreePrivateBytes": self.EVIL, "Command": self.EVIL}]
                    d["findings"] = [{"Severity": self.EVIL, "Title": self.EVIL, "Who": self.EVIL, "Why": self.EVIL}]
                with open(os.path.join(s, n), "w", encoding="utf-8") as f:
                    json.dump(d, f)
        for r in ("done", "skipped"):
            self.cmd("log-action", "--category", self.EVIL, "--action", self.EVIL, "--target", self.EVIL, "--command", self.EVIL, "--note", self.EVIL, "--undo-hint", self.EVIL, "--evidence", self.EVIL, "--result", r)
        with open(os.path.join(s, "actions.jsonl"), "a") as f:
            f.write(json.dumps({"result": self.EVIL, "action": [self.EVIL], "bytesFreed": self.EVIL, "reversible": self.EVIL}) + "\nnot json\n")
        for lang in ("en", "zh-TW"):
            code, _, err = self.cmd("build-report", "--title", self.EVIL, "--lang", lang)
            self.assertEqual((code, err), (0, ""))
            page = self.html()
            t = Tags()
            t.feed(page)
            self.assertFalse({"script", "img", "link", "iframe", "a", "base", "form"} & set(t.tags))
            self.assertFalse([a for a in t.attrs if a[0].startswith("on") or a[0] in ("src", "href")])
            self.assertIn("default-src 'none'", page)
            self.assertNotIn("http://", page)
            self.assertNotIn("https://", page)
            self.assertIn("alert(1)", t.text)  # 內容還在，只是跳脫了
        self.assertEqual(os.stat(os.path.join(s, "report.html")).st_mode & 0o777, 0o600)

    def test_broken_or_missing_json(self):
        s = self.session()
        self.assertEqual(self.cmd("build-report")[0], 0)
        for n in ("baseline", "overview", "health", "cleanup-targets", "large-items", "dev-artifacts", "system-items", "startup", "memory"):
            for bad in ("{", "[]", "[1]", '"x"', '{"targets": 1, "items": [1], "findings": {}, "apps": null, "cpu": 3, "drives": "x", "recycleBin": []}'):
                with open(os.path.join(s, n + ".json"), "w") as f:
                    f.write(bad)
                self.assertEqual(self.cmd("build-report")[0], 0, (n, bad))

    def test_actions_and_totals(self):
        self.cmd("log-action", "--category", "Cleanup", "--action", "uv cache prune", "--bytes-freed", str(3 << 30), "--reversible", "reinstall")
        self.cmd("log-action", "--category", "Cleanup", "--action", "docker", "--result", "pending", "--note", "ask first")
        self.cmd("build-report")
        page = self.html()
        self.assertIn("3.00 GB", page)
        self.assertIn("ask first", page)
        self.cmd("build-report", "--lang", "zh-TW")
        self.assertIn("清理與變更紀錄", self.html())


class Cli(Base):
    COMMANDS = ["new-session", "scan-overview", "scan-cleanup-targets", "scan-large-items", "scan-dev-artifacts", "scan-system-items", "scan-startup", "scan-memory", "health-check", "clean-old-files",
                "clear-folder", "trash", "measure-free", "log-action", "build-report"]

    def test_help_in_both_languages(self):
        for c in self.COMMANDS:
            for lang in ("en", "zh-TW"):
                code, out, _ = self.run_cli(c, "--lang", lang, "--help")
                self.assertEqual(code, 0)
                self.assertEqual(bool(re.search("[\u4e00-\u9fff]", out)), lang == "zh-TW", c)

    def test_language_follows_session(self):
        with mock.patch.dict(os.environ):
            del os.environ["PCC_LANG"]
            s = self.run_cli("new-session", "--lang", "zh-TW")[1].strip()
            self.assertIn("已記錄", self.run_cli("log-action", "--session-dir", s, "--category", "a", "--action", "b")[1])
            self.assertIn("Logged", self.run_cli("log-action", "--session-dir", s, "--category", "a", "--action", "b", "--lang", "en")[1])

    def test_usage_errors(self):
        for argv in ([], ["nope"], ["trash"], ["clear-folder", "--session-dir", self.session()], ["scan-overview"]):
            self.assertEqual(self.run_cli(*argv)[0], 2, argv)
        # 不接受縮寫：--app 不能被當成 --apply
        self.file(f"{CACHE}/pip/x")
        self.assertEqual(self.cmd("clear-folder", "--path", self.path(f"{CACHE}/pip"), "--app")[0], 2)
        self.assertTrue(os.path.exists(self.path(f"{CACHE}/pip/x")))

    def test_baseline(self):
        s = self.session()
        self.assertTrue(s.startswith(self.path("PCCleanup") + "/"))
        b = self.load("baseline.json")
        self.assertEqual(sorted(b), ["createdAt", "drives", "isAdmin", "lang", "skillVersion"])
        self.assertEqual(b["drives"][0]["Drive"], "/")
        self.assertTrue(MountTable.load().is_point("/"))


if __name__ == "__main__":
    unittest.main()
