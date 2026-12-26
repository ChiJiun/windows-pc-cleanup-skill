"""clear-folder、clean-old-files、trash。"""
from __future__ import annotations

import os
import signal
import stat
import subprocess
import sys
import time
import unittest
from unittest import mock
from urllib.parse import unquote_to_bytes

from helper import IS_LINUX, IS_MAC, Base, as_root

from pcclib import delete, interrupt, trash
from pcclib.common import PccError
from pcclib.fsutil import Mount, MountTable
from pcclib.guard import CLEAR, Guard, Target
from pcclib.procs import Proc
from pcclib.runcmd import Runner


class ClearFolder(Base):
    def test_dry_run_changes_nothing(self):
        self.file(".cache/pip/a/b")
        self.session()
        before = self.tree()
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"))
        self.assertEqual(code, 0)
        self.assertIn("Dry run", out)
        self.assertEqual(self.tree(), before)
        self.assertEqual(self.actions(), [])

    def test_apply_empties_folder_and_logs(self):
        p = self.file(".cache/pip/a/b", 10000)
        self.file(".cache/composer/keep")
        size = os.stat(p).st_blocks * 512
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--label", "pip", "--apply")
        self.assertEqual(code, 0, out)
        self.assertEqual(os.listdir(self.path(".cache/pip")), [])
        self.assertTrue(os.path.exists(self.path(".cache/composer/keep")))
        a, = self.actions()
        self.assertEqual(list(a), ["time", "category", "action", "target", "command", "bytesFreed", "result", "reversible", "undoHint", "evidence", "note", "user", "host"])
        self.assertEqual((a["bytesFreed"], a["result"], a["reversible"], a["target"]), (size, "done", "no", self.path(".cache/pip")))
        self.assertRegex(a["time"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d$")

    def test_links_are_removed_not_followed(self):
        keep = self.file("Documents/keep.txt")
        self.file(".cache/pip/x")
        os.symlink(self.path("Documents"), self.path(".cache/pip/dir-link"))
        os.symlink(keep, self.path(".cache/pip/file-link"))
        self.assertEqual(self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")[0], 0)
        self.assertEqual(os.listdir(self.path(".cache/pip")), [])
        self.assertEqual(os.path.getsize(keep), 5000)

    def test_target_may_be_a_link_to_a_cache(self):
        self.file(".cache/pip/x")
        real = os.path.join(self.home, ".cache", "yarn")
        os.rename(self.path(".cache/pip"), real)
        os.symlink(real, self.path(".cache/pip"))
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(code, 0)
        self.assertIn(real, out)
        self.assertEqual(os.listdir(real), [])
        self.assertTrue(os.path.islink(self.path(".cache/pip")))

    def test_hard_links_free_nothing_until_last(self):
        a = self.file(".cache/pip/a", 8192)
        os.link(a, self.path(".cache/pip/b"))
        c = self.file(".cache/pip/c", 8192)
        os.link(c, self.path("outside"))
        size = os.stat(a).st_blocks * 512
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"))
        self.assertIn("1 more files have hard links elsewhere", out)
        self.assertIn(delete.fmt_size(size), out)
        self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(self.actions()[0]["bytesFreed"], size)
        self.assertTrue(os.path.exists(self.path("outside")))

    def test_refusal_is_logged_and_nothing_deleted(self):
        self.file("Documents/a")
        code, _, err = self.cmd("clear-folder", "--path", self.path("Documents"), "--apply")
        self.assertEqual(code, 2)
        self.assertIn("Refusing", err)
        self.assertEqual(self.actions()[0]["result"], "skipped")
        self.assertTrue(os.path.exists(self.path("Documents/a")))

    def test_root_is_refused(self):
        self.file(".cache/pip/a")
        s = self.session()
        with as_root(), mock.patch("pcclib.cli.open_session", return_value=s):
            for argv in (["clear-folder", "--path", self.path(".cache/pip")], ["clean-old-files", "--path", self.path(".cache/pip"), "--older-than-days", "0"], ["trash", "--path", self.path(".cache/pip")]):
                for extra in ([], ["--apply"]):
                    code, _, err = self.cmd(*argv, *extra)
                    self.assertEqual(code, 2)
                    self.assertIn("root", err)
        self.assertTrue(os.path.exists(self.path(".cache/pip/a")))

    def test_running_program_aborts(self):
        self.file(".cache/pip/a")
        prog = "/opt/x/pcc-sleeper"
        fake = Proc(pid=999999, ppid=1, uid=os.getuid(), name="pcc-sleeper", exe=prog, cmd=[prog], start=1.0)
        with mock.patch("pcclib.delete.list_procs", return_value=[fake]):
            for names in ("pcc-sleeper", "foo,PCC-Sleeper"):
                code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--process-names", names, "--apply")
                self.assertEqual(code, 3)
                self.assertIn("pcc-sleeper", out.lower())
            code, _, _ = self.cmd("trash", "--path", self.path(".cache/pip"), "--process-names", "pcc-sleeper", "--apply")
            self.assertEqual(code, 3)
        self.assertTrue(os.path.exists(self.path(".cache/pip/a")))
        self.assertEqual({a["result"] for a in self.actions()}, {"skipped"})

    def test_program_working_inside_folder_aborts(self):
        self.file(".cache/pip/a")
        p = subprocess.Popen([sys.executable, "-c", "print('ready', flush=True); import time; time.sleep(60)"], cwd=self.path(".cache/pip"), stdout=subprocess.PIPE)
        try:
            p.stdout.readline()
            code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        finally:
            p.kill()
            p.wait()
            p.stdout.close()
        self.assertEqual(code, 3, out)
        self.assertIn(str(p.pid), out)
        self.assertTrue(os.path.exists(self.path(".cache/pip/a")))

    def test_many_command_lines_do_not_hide_a_real_user(self):
        """5 個程序只是命令列提到這個路徑，第 6 個的工作目錄在裡面：仍然要中止。"""
        self.file(".cache/pip/a")
        d = self.path(".cache/pip")
        fakes = [Proc(pid=900000 + i, ppid=1, uid=os.getuid(), name="editor", cmd=["editor", d] if IS_LINUX else f"editor {d}") for i in range(5)]
        fakes.append(Proc(pid=900009, ppid=1, uid=os.getuid(), name="worker"))
        real = delete.Usage

        def usage(procs, runner):
            u = real(procs, runner)
            u.cwd = {900009: d}
            return u

        with mock.patch("pcclib.delete.list_procs", return_value=fakes), mock.patch("pcclib.delete.Usage", usage):
            for name in ("clear-folder", "clean-old-files", "trash"):
                code, out, _ = self.cmd(name, "--path", d, "--apply")
                self.assertEqual(code, 3)
                self.assertIn("worker (PID 900009)", out)
                self.assertNotIn("editor", out)
        self.assertTrue(os.path.exists(self.path(".cache/pip/a")))

    def test_failures_after_deletion_do_not_lose_the_record(self):
        """刪除途中資料夾被改名（量不到可用空間）、明細檔寫不進去：actions.jsonl 仍然要有紀錄。"""
        self.file(".cache/pip/a")
        self.file(".cache/pip/b")
        real, once = os.unlink, []

        def evil(p, *a, **kw):
            if kw.get("dir_fd") is not None and not once:
                once.append(1)
                os.rename(self.path(".cache/pip"), self.path(".cache/pip2"))
            return real(p, *a, **kw)

        with mock.patch("os.unlink", evil):
            self.assertEqual(self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")[0], 0)
        a = self.actions()[-1]
        self.assertEqual((a["result"], a["target"]), ("done", self.path(".cache/pip")))
        self.assertGreater(a["bytesFreed"], 0)
        self.assertIn("could not be measured", a["note"])
        self.file(".cache/yarn/a", days_old=30)
        with mock.patch("pcclib.delete.write_private", side_effect=OSError(28, "No space left on device")), mock.patch("pcclib.delete.time.time", return_value=time.time() + 90 * 86400):
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--apply")[0], 0)
        a = self.actions()[-1]
        self.assertEqual((a["result"], a["evidence"]), ("done", ""))
        self.assertIn("No space left", a["note"])

    def test_signals_stop_and_still_record(self):
        """關掉終端機（SIGHUP）、kill、Ctrl+C：停下來，已刪除的寫進紀錄。"""
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            self.addCleanup(signal.signal, s, signal.getsignal(s))
            signal.signal(s, signal.SIG_DFL)
        interrupt.install()
        real = os.unlink
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            with self.subTest(sig):
                for n in "abc":
                    self.file(".cache/pip/" + n)

                def evil(p, *a, sig=sig, **kw):
                    real(p, *a, **kw)
                    if kw.get("dir_fd") is not None:
                        os.kill(os.getpid(), sig)

                with mock.patch("os.unlink", evil):
                    self.assertEqual(self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")[0], 1)
                a = self.actions()[-1]
                self.assertEqual(a["result"], "partial")
                self.assertGreater(a["bytesFreed"], 0)
                self.assertEqual(sorted(os.listdir(self.path(".cache/pip"))), ["b", "c"])

    def test_ignored_hangup_stays_ignored(self):
        self.addCleanup(signal.signal, signal.SIGHUP, signal.getsignal(signal.SIGHUP))
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        with mock.patch("signal.signal") as m:
            interrupt.install()
        self.assertEqual([c.args[0] for c in m.call_args_list], [signal.SIGINT, signal.SIGTERM])

    def test_unknown_process_list_fails_closed(self):
        self.file(".cache/pip/a")
        with mock.patch("pcclib.delete.list_procs", side_effect=OSError("no")):
            self.assertEqual(self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--process-names", "x", "--apply")[0], 2)
        self.assertTrue(os.path.exists(self.path(".cache/pip/a")))

    def test_known_app_is_checked_without_process_names(self):
        rel = "Library/Caches/Google/Chrome" if IS_MAC else ".cache/google-chrome"
        self.file(rel + "/Default/Cache/x")
        self.assertIn("chrome", delete.known_procs(self.path(rel)))
        self.assertIn("chrome", delete.known_procs(self.path(rel, "Default/Cache")))
        self.assertEqual(delete.known_procs(self.path(".cache/pip")), [])
        # 沒有列在清單裡的快取，用資料夾名稱當程式名稱
        self.file(f"{'Library/Caches' if IS_MAC else '.cache'}/com.vendor.someapp/x")
        self.assertIn("someapp", delete.known_procs(self.path("Library/Caches" if IS_MAC else ".cache", "com.vendor.someapp")))

    def test_strange_names(self):
        """換行、引號、終端機控制碼、非 UTF-8（macOS 不允許）的檔名都刪得掉，輸出是合法的 UTF-8。"""
        names = ["a\nb", "c\x1b[31m", "'q\" $x", "-rf", "中文"]
        for n in names:
            self.file(".cache/pip/" + n)
        if IS_LINUX:
            with open(os.fsencode(self.path(".cache/pip/")) + b"\xff\xfe", "wb") as f:
                f.write(b"x")
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(code, 0)
        self.assertNotIn("\x1b", out)
        out.encode("utf-8")
        self.assertEqual(os.listdir(self.path(".cache/pip")), [])

    def test_unreadable_parts_are_reported(self):
        self.file(".cache/pip/ok")
        self.file(".cache/pip/locked/x")
        os.chmod(self.path(".cache/pip/locked"), 0o500)
        self.addCleanup(os.chmod, self.path(".cache/pip/locked"), 0o700)
        code, _, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        a = self.actions()[0]
        self.assertEqual((code, a["result"]), (1, "partial"))
        self.assertTrue(os.path.exists(self.path(".cache/pip/locked/x")))
        self.assertEqual(stat.S_IMODE(os.stat(self.path(".cache/pip/locked")).st_mode), 0o500)  # 不改權限
        with open(os.path.join(self.session(), a["evidence"]), encoding="utf-8") as f:
            self.assertIn("locked", f.read())


class Race(Base):
    """檢查之後、刪除之前被換掉（TOCTOU）。"""

    def target(self) -> Target:
        self.file(".cache/pip/sub/a")
        self.file("Documents/keep")
        return Guard(MountTable.load()).check(self.path(".cache/pip"), CLEAR)

    def swap(self, rel: str, to: str) -> None:
        os.rename(self.path(rel), os.path.join(self.tmp, "aside"))
        os.symlink(self.path(to), self.path(rel))

    def test_target_replaced_by_link(self):
        t = self.target()
        self.swap(".cache/pip", "Documents")
        with self.assertRaises(PccError):
            delete.sweep(t, MountTable.load(), True)
        self.assertTrue(os.path.exists(self.path("Documents/keep")))

    def test_target_replaced_by_folder(self):
        t = self.target()
        os.rename(self.path(".cache/pip"), os.path.join(self.tmp, "aside"))
        os.rename(self.path("Documents"), self.path(".cache/pip"))
        with self.assertRaises(PccError):
            delete.sweep(t, MountTable.load(), True)
        self.assertTrue(os.path.exists(self.path(".cache/pip/keep")))

    def test_parent_replaced_by_link(self):
        t = self.target()
        self.file("Documents/pip/keep2")
        self.swap(".cache", "Documents")
        with self.assertRaises(PccError):
            delete.sweep(t, MountTable.load(), True)
        self.assertTrue(os.path.exists(self.path("Documents/pip/keep2")))

    def test_subfolder_replaced_between_stat_and_open(self):
        """在 lstat 之後、openat 之前把子資料夾換成連結：O_NOFOLLOW 讓開啟失敗。換成另一個資料夾：編號不符。"""
        for kind in ("link", "folder"):
            with self.subTest(kind):
                t = self.target()
                real_open, done = os.open, []

                def evil(path, flags, *a, **kw):
                    if path == "sub" and not done:
                        done.append(1)
                        os.rename(self.path(".cache/pip/sub"), os.path.join(self.tmp, "sub-" + kind))
                        if kind == "link":
                            os.symlink(self.path("Documents"), self.path(".cache/pip/sub"))
                        else:
                            os.rename(self.path("Documents"), self.path(".cache/pip/sub"))
                    return real_open(path, flags, *a, **kw)

                with mock.patch("os.open", evil):
                    r = delete.sweep(t, MountTable.load(), True)
                self.assertEqual(len(r.failed), 1)
                self.assertTrue(os.path.exists(self.path("Documents/keep" if kind == "link" else ".cache/pip/sub/keep")))
                if kind == "link":
                    os.unlink(self.path(".cache/pip/sub"))

    def test_location_changed_before_apply(self):
        """試跑的計算和真正刪除之間，路徑改指到別的地方。"""
        self.target()
        self.file(".cache/composer/keep")
        os.rename(self.path(".cache/pip"), self.path(".cache/yarn"))
        os.symlink(self.path(".cache/yarn"), self.path(".cache/pip"))
        real_sweep = delete.sweep

        def evil(target, mounts, apply, *a, **kw):
            r = real_sweep(target, mounts, apply, *a, **kw)
            if not apply:
                os.unlink(self.path(".cache/pip"))
                os.symlink(self.path(".cache/composer"), self.path(".cache/pip"))
            return r

        with mock.patch("pcclib.delete.sweep", evil):
            code, _, err = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(code, 2)
        self.assertIn("changed", err)
        self.assertTrue(os.path.exists(self.path(".cache/composer/keep")))
        self.assertTrue(os.path.exists(self.path(".cache/yarn/sub/a")))

    def test_other_file_system_is_not_entered(self):
        t = self.target()
        t.fs_dev += 1
        r = delete.sweep(t, MountTable.load(), True)
        self.assertTrue(os.path.exists(self.path(".cache/pip/sub/a")))
        self.assertEqual(len(r.failed), 1)

    def test_mount_point_inside_is_not_entered(self):
        """檢查之後才掛上來的磁碟。"""
        t = self.target()
        m = MountTable([*MountTable.load().mounts, Mount(self.path(".cache/pip/sub"), "ext4")])
        r = delete.sweep(t, m, True)
        self.assertTrue(os.path.exists(self.path(".cache/pip/sub/a")))
        self.assertEqual([w for _, w in r.failed], ["mount point"])

    def test_interrupt_is_recorded(self):
        self.target()
        self.file(".cache/pip/0")
        real_unlink, n = os.unlink, []

        def evil(path, *a, **kw):
            if kw.get("dir_fd") is not None and path in ("0", "a"):
                n.append(path)
                if len(n) == 2:
                    raise KeyboardInterrupt
            return real_unlink(path, *a, **kw)

        with mock.patch("os.unlink", evil):
            code, _, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(code, 1)
        self.assertEqual(self.actions()[0]["result"], "partial")
        self.assertGreater(self.actions()[0]["bytesFreed"], 0)


class Interrupted(Base):
    """真的動手之前收到中斷：什麼都不能刪、不能搬，結束代碼 130。訊號在指定的函式被呼叫時送出，不靠計時。"""

    def setUp(self):
        super().setUp()
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            self.addCleanup(signal.signal, s, signal.getsignal(s))
            signal.signal(s, signal.SIG_DFL)
        interrupt.install()

    def check(self, where: str, nth: int, send, commands=("clear-folder", "clean-old-files", "trash"), modes=((), ("--apply",))) -> None:
        """第 nth 次呼叫 where 時執行 send(訊號)，再照常做完那個函式。"""
        module, _, name = where.rpartition(".")
        owner = sys.modules.get(module) or getattr(sys.modules[module.rpartition(".")[0]], module.rpartition(".")[2])
        real = getattr(owner, name)
        for command in commands:
            for mode in modes:
                for sig in (signal.SIGINT, signal.SIGTERM):
                    with self.subTest(command, where=where, nth=nth, mode=mode, sig=sig):
                        for n in "abc":
                            self.file(".cache/pip/" + n)
                        before, logged, calls = self.tree(self.path(".cache")), len(self.actions(True)), []

                        def hook(*a, sig=sig, calls=calls, **kw):
                            calls.append(1)
                            if len(calls) == nth:
                                send(sig)
                            return real(*a, **kw)

                        with mock.patch(where, hook), mock.patch("pcclib.delete.time.time", return_value=time.time() + 30 * 86400):
                            code, out, err = self.cmd(command, "--path", self.path(".cache/pip"), *mode)
                        self.assertGreaterEqual(len(calls), nth)
                        self.assertEqual(code, 130, out + err)
                        self.assertEqual(self.tree(self.path(".cache")), before)
                        self.assertNotIn("Dry run", out)
                        self.assertNotIn("done", [a["result"] for a in self.actions(True)[logged:]])

    @staticmethod
    def send(sig) -> None:
        os.kill(os.getpid(), sig)

    def test_while_estimating(self):
        self.check("pcclib.delete.Sweep.account", 2, self.send, ("clear-folder", "clean-old-files"))
        self.check("pcclib.trash.measure", 1, self.send, ("trash",))

    def test_estimate_cut_short_is_not_shown(self):
        self.file(".cache/pip/a")
        with mock.patch("pcclib.delete.interrupt.hit", return_value=True):
            code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"))
        self.assertEqual((code, out), (130, ""))

    def test_while_checking(self):
        self.check("pcclib.guard.find_nested", 1, self.send)
        self.check("pcclib.guard.Guard._profile_reason", 1, self.send)
        self.check("pcclib.delete.list_procs", 1, self.send)

    def test_while_checking_again_before_the_real_thing(self):
        self.check("pcclib.guard.find_nested", 2, self.send, modes=(("--apply",),))

    def test_swallowed_exception_is_not_forgotten(self):
        """例外剛好在 __del__ 裡丟出：Python 只印出來就繼續。之後仍然不能開始刪除或搬移。"""
        class Quiet:
            def __init__(self, sig):
                self.sig = sig

            def __del__(self):
                os.kill(os.getpid(), self.sig)
                for _ in range(100):  # 讓處理常式一定在這裡面執行
                    pass

        seen = []
        with mock.patch("sys.unraisablehook", lambda x: seen.append(x.exc_type)):
            self.check("pcclib.guard.find_nested", 1, Quiet)
            self.check("pcclib.delete.list_procs", 1, Quiet)
            self.check("pcclib.guard.find_nested", 2, Quiet, modes=(("--apply",),))
        self.assertEqual(set(seen), {KeyboardInterrupt})

    def test_just_before_the_move(self):
        """已經開始準備搬（建立 .trashinfo、寫 pending）才收到：不搬、收掉 .trashinfo，pending 有對應的結果。"""
        for where in ("pcclib.trash._open_own_dir", "pcclib.trash._absent"):
            self.check(where, 1, self.send, ("trash",), (("--apply",),))
        self.assertEqual({a["result"] for a in self.actions()}, {"failed"})
        self.assertIn("Interrupted", self.actions()[-1]["note"])
        base = trash.trash_dir()
        self.assertEqual([f for _d, _s, files in os.walk(base) for f in files], [])

    def test_while_waiting_for_a_command(self):
        """等外部指令時收到中斷：不能當成指令失敗就繼續，也不能把指令留在背景。"""
        real, started = subprocess.Popen.communicate, []
        for sig in (signal.SIGINT, signal.SIGTERM):
            def wait(p, *a, sig=sig, **kw):
                started.append(p)
                self.send(sig)
                return real(p, *a, **kw)

            with self.subTest(sig), mock.patch("subprocess.Popen.communicate", wait), self.assertRaises(KeyboardInterrupt):
                Runner(MountTable.load()).run(["/bin/sh", "-c", "exec sleep 60"])
        self.assertEqual([p.returncode for p in started], [-signal.SIGKILL] * 2)


class CleanOldFiles(Base):
    """剛建立的檔案 ctime 是現在，所以用調整時鐘的方式模擬「10 天後」。"""

    def later(self, days: float):
        now = time.time() + days * 86400
        return mock.patch("pcclib.delete.time.time", return_value=now)

    def test_only_old_files(self):
        self.file(".cache/yarn/old", days_old=30)
        self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--apply")[0], 0)
        # mtime 很舊、但剛放進來（ctime 是現在）：保留
        self.assertTrue(os.path.exists(self.path(".cache/yarn/old")))
        self.file(".cache/yarn/d/new")
        os.symlink(self.home, self.path(".cache/yarn/link"))
        os.makedirs(self.path(".cache/yarn/empty"))
        with self.later(10):
            os.utime(self.path(".cache/yarn/d/new"), (time.time(), time.time() + 9 * 86400))
            before = self.tree()
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--older-than-days", "7")[0], 0)
            self.assertEqual(self.tree(), before | {k: v for k, v in self.tree().items() if k.startswith(self.session())})
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--older-than-days", "7", "--exclude-top-level", "emp*", "--apply")[0], 0)
        self.assertEqual(sorted(os.listdir(self.path(".cache/yarn"))), ["d", "empty", "link"])
        a = self.actions()[-1]
        with open(os.path.join(self.session(), a["evidence"]), encoding="utf-8") as f:
            self.assertRegex(f.read(), r"DELETED\t\d+\t.*/old\n")

    def test_empty_old_folders_are_removed(self):
        self.file(".cache/yarn/a/b/c")
        with self.later(10):
            self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--apply")
        self.assertEqual(os.listdir(self.path(".cache/yarn")), [])

    def test_hard_links_same_result_as_dry_run(self):
        """刪掉一個硬連結會更新另一個的 ctime；實際執行仍要和試跑一樣兩個都刪。"""
        a = self.file(".cache/yarn/a", 8192)
        os.link(a, self.path(".cache/yarn/b"))
        size, real, now = os.stat(a).st_blocks * 512, os.stat, time.time()

        class Newer:
            def __init__(self, st):
                self.st = st

            def __getattr__(self, n):
                return self.st.st_ctime + 20 * 86400 if n == "st_ctime" else getattr(self.st, n)

        def stat_later(p, *x, **kw):  # 時鐘是調整出來的，被更新的 ctime 也要跟著往後
            st = real(p, *x, **kw)
            return Newer(st) if p == "b" and st.st_nlink == 1 else st

        with mock.patch("pcclib.delete.time.time", return_value=now + 10 * 86400), mock.patch("os.stat", stat_later):
            _, out, _ = self.cmd("clean-old-files", "--path", self.path(".cache/yarn"))
            self.assertIn("2 files", out)
            self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--apply")
        self.assertEqual(os.listdir(self.path(".cache/yarn")), [])
        self.assertEqual(self.actions()[-1]["bytesFreed"], size)

    def test_unknown_cache_stays_with_apply(self):
        """名單外的快取：加了 --apply 也不永久刪除，並記下沒有執行。"""
        keep = [self.file(x, days_old=99) for x in (".cache/some-app/a", "Library/Caches/some-app/a", ".cache/chrome-devtools-mcp/chrome-profile/Default/Cookies", ".var/app/org.x/cache/y/a")]
        for p in keep:
            for name in ("clear-folder", "clean-old-files"):
                with self.later(100):
                    self.assertEqual(self.cmd(name, "--path", os.path.dirname(p), "--apply")[0], 2, p)
            self.assertTrue(os.path.exists(p), p)
        self.assertEqual({a["result"] for a in self.actions()}, {"skipped"})

    def test_personal_folder_is_refused(self):
        self.file("Downloads/a")
        with self.later(100):
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path("Downloads"), "--apply")[0], 2)
        self.assertTrue(os.path.exists(self.path("Downloads/a")))

    def test_negative_days(self):
        self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/yarn"), "--older-than-days", "-1")[0], 2)


class Trash(Base):
    def dir(self) -> str:
        return self.path(".Trash") if IS_MAC else self.path(".local/share/Trash/files")

    def test_dry_run(self):
        p = self.file("Downloads/a b.iso")
        self.session()
        before = self.tree()
        self.assertEqual(self.cmd("trash", "--path", p)[0], 0)
        self.assertEqual(self.tree(), before)

    def test_move_and_restore(self):
        p = self.file("Downloads/a b%中.iso")
        code, out, _ = self.cmd("trash", "--path", p, "--apply")
        self.assertEqual(code, 0, out)
        self.assertFalse(os.path.exists(p))
        self.assertEqual(os.listdir(self.dir()), ["a b%中.iso"] if IS_LINUX else os.listdir(self.dir()))
        a, = self.actions()
        self.assertEqual((a["result"], a["reversible"], a["bytesFreed"], a["target"]), ("done", "recycle-bin", 0, p))
        # 還原指令真的能還原
        cmd = a["undoHint"][a["undoHint"].index("mv -n "):]
        subprocess.run(["/bin/sh", "-c", cmd], check=True)
        self.assertEqual(os.path.getsize(p), 5000)

    @unittest.skipUnless(IS_LINUX, "FreeDesktop 規格")
    def test_trashinfo_follows_spec(self):
        names = ["新 檔\n名", "50%", os.fsdecode(b"\xff\xfe")]
        for n in names:
            self.assertEqual(self.cmd("trash", "--path", self.file("Downloads/" + n), "--apply")[0], 0)
        info = self.path(".local/share/Trash/info")
        self.assertEqual(sorted(os.listdir(info)), sorted(n + ".trashinfo" for n in names))
        for n in names:
            with open(os.path.join(info, n + ".trashinfo"), "rb") as f:
                head, path, date = f.read().decode("ascii").splitlines()
            self.assertEqual(head, "[Trash Info]")
            self.assertEqual(unquote_to_bytes(path[5:]), os.fsencode(self.path("Downloads", n)))
            self.assertRegex(date, r"^DeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d$")
        self.assertEqual(stat.S_IMODE(os.stat(self.path(".local/share/Trash")).st_mode), 0o700)

    def test_same_name_never_overwrites(self):
        for i in range(3):
            p = self.file("Downloads/same", 1000 + i)
            self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 0)
        self.assertEqual(sorted(os.path.getsize(os.path.join(self.dir(), n)) for n in os.listdir(self.dir())), [1000, 1001, 1002])

    def test_long_name(self):
        p = self.file("Downloads/" + "長" * 84)
        self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 0)
        self.assertFalse(os.path.exists(p))

    def test_symlink_itself_is_moved(self):
        keep = self.file("Documents/keep")
        os.mkdir(self.path("Downloads"))
        os.symlink(self.path("Documents"), self.path("Downloads/link"))
        self.assertEqual(self.cmd("trash", "--path", self.path("Downloads/link"), "--apply")[0], 0)
        self.assertFalse(os.path.lexists(self.path("Downloads/link")))
        self.assertTrue(os.path.exists(keep))

    def test_cross_device_is_refused(self):
        p = self.file("Downloads/a")
        real = os.fstat

        class Fake:
            def __init__(self, st):
                self.st = st

            def __getattr__(self, n):
                return self.st.st_dev + 1 if n == "st_dev" else getattr(self.st, n)

        with mock.patch("pcclib.trash.os.fstat", lambda fd: Fake(real(fd))):
            code, out, _ = self.cmd("trash", "--path", p, "--apply")
        self.assertEqual(code, 1)
        self.assertIn("same file system", out)
        self.assertTrue(os.path.exists(p))
        self.assertEqual(self.actions()[0]["result"], "failed")
        if IS_LINUX:
            self.assertEqual(os.listdir(self.path(".local/share/Trash/info")), [])

    def test_exdev_from_rename_keeps_file(self):
        p = self.file("Downloads/a")
        with mock.patch("pcclib.trash.os.rename", side_effect=OSError(18, "Invalid cross-device link")):
            self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 1)
        self.assertTrue(os.path.exists(p))
        if IS_LINUX:
            self.assertEqual(os.listdir(self.path(".local/share/Trash/info")), [])

    def test_trash_that_is_a_link_is_refused(self):
        p = self.file("Downloads/a")
        os.makedirs(self.path("elsewhere"))
        base = trash.trash_dir()
        os.makedirs(os.path.dirname(base), exist_ok=True)
        os.symlink(self.path("elsewhere"), base)
        self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 1)
        self.assertTrue(os.path.exists(p))
        self.assertEqual(os.listdir(self.path("elsewhere")), [])

    def test_replaced_after_check(self):
        p = self.file("Downloads/a")
        real = trash.move_to_trash

        def evil(target, mounts, before):
            os.rename(p, p + ".old")
            self.file("Downloads/a", 1)
            return real(target, mounts, before)

        with mock.patch("pcclib.trash.move_to_trash", evil):
            self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 1)
        self.assertEqual(os.path.getsize(p), 1)

    def test_cloud_and_app_data_stay_in_place(self):
        """--apply 也不會動：同步資料夾、瀏覽器設定檔、程式設定，以及搬到別處的設定資料夾。"""
        keep = [self.file(x) for x in ("Dropbox/work/report.txt", "OneDrive - Contoso/cache/x", "Nextcloud/a", "Google Drive/a", "Sync/a", "Documents/Dropbox/a", ".config/mozilla/firefox/ab.default/logins.json",
                                       ".config/nvim/init.lua", ".local/share/app/db", "cfg/google-chrome/Default/Bookmarks", "data/keyrings/login.keyring", ".cache/rclone/vfs/r/a", "projects/src/main.c")]
        with mock.patch.dict(os.environ, XDG_CONFIG_HOME=self.path("cfg"), XDG_DATA_HOME=self.path("data")):
            for p in keep:
                for q in (p, os.path.dirname(p)):
                    self.assertEqual(self.cmd("trash", "--path", q, "--apply")[0], 2, q)
        for p in keep:
            self.assertTrue(os.path.exists(p), p)
        self.assertEqual({a["result"] for a in self.actions(True)}, {"skipped"})

    def test_leftover_with_same_name_is_not_overwritten(self):
        """垃圾桶裡已經有同名的項目（Linux：而且沒有 .trashinfo）：換一個名稱。"""
        old = self.file((".Trash" if IS_MAC else ".local/share/Trash/files") + "/a", 77)
        os.chmod(os.path.dirname(os.path.dirname(old)), 0o700)
        self.assertEqual(self.cmd("trash", "--path", self.file("Downloads/a", 1), "--apply")[0], 0)
        self.assertEqual(os.path.getsize(old), 77)
        self.assertEqual(len(os.listdir(self.dir())), 2)
        if IS_LINUX:
            self.assertEqual(len(os.listdir(self.path(".local/share/Trash/info"))), 1)

    def test_trash_owned_by_someone_else(self):
        os.mkdir(self.path("t"))
        os.close(trash._open_own_dir(self.path("t"), False, MountTable.load()))
        with mock.patch("os.geteuid", return_value=os.geteuid() + 1), self.assertRaises(trash.TrashError) as cm:
            trash._open_own_dir(self.path("t"), False, MountTable.load())
        self.assertIn("not owned", str(cm.exception))

    def test_replaced_during_move(self):
        """核對之後、改名之前被換掉：能放回就放回；原位置又有同名項目時不蓋掉它，並照實說明。"""
        for again in (False, True):
            with self.subTest(again=again):
                p, real, n = self.file("Downloads/a", 5000), os.rename, []

                def evil(src, dst, again=again, p=p, real=real, n=n, **kw):
                    n.append(1)
                    if len(n) == 1:
                        real(p, p + ".mine")
                        self.file("Downloads/a", 11)
                        real(src, dst, **kw)
                        if again:
                            self.file("Downloads/a", 22)
                        return
                    real(src, dst, **kw)

                with mock.patch("pcclib.trash.os.rename", evil):
                    code, out, _ = self.cmd("trash", "--path", p, "--apply")
                self.assertEqual(code, 1)
                self.assertEqual(os.path.getsize(p + ".mine"), 5000)
                a = self.actions()[-1]
                if again:
                    self.assertEqual((os.path.getsize(p), a["result"]), (22, "partial"))
                    self.assertIn("not put back", out)
                    self.assertEqual([os.path.getsize(os.path.join(self.dir(), x)) for x in os.listdir(self.dir())], [11])
                else:
                    self.assertEqual((os.path.getsize(p), a["result"]), (11, "failed"))
                    self.assertIn("has been put back", out)
                    self.assertEqual(os.listdir(self.dir()), [])

    def test_killed_during_move_can_be_traced(self):
        """搬完、寫結果之前被強制結束：actions.jsonl 已經有原位置、垃圾桶裡的位置與還原指令。"""
        p, real = self.file("Downloads/a"), trash._move

        class Killed(BaseException):
            pass

        def die(*a):
            real(*a)
            raise Killed

        with mock.patch("pcclib.trash._move", die), self.assertRaises(Killed):
            self.cmd("trash", "--path", p, "--apply")
        a, = self.actions(True)
        where = os.path.join(self.dir(), "a")
        self.assertEqual((a["result"], a["target"]), ("pending", p))
        self.assertIn(where, a["note"])
        self.assertIn(f"mv -n {where} {p}", a["undoHint"])
        self.assertTrue(os.path.exists(where))

    def test_interrupt_stops_before_the_next_item(self):
        """第一項失敗、途中收到 SIGTERM：以前走 continue 會跳過檢查，第二項照樣搬走。"""
        for error in (trash.TrashError("x"), trash.Stranded("x"), None):
            with self.subTest(type(error).__name__):
                a, b, real, n = self.file("Downloads/a"), self.file("Downloads/b"), trash.move_to_trash, []

                def move(*args, n=n, real=real, error=error):
                    n.append(1)
                    interrupt._handler(signal.SIGTERM, None)
                    if error:
                        raise error
                    return real(*args)

                with mock.patch("pcclib.trash.move_to_trash", move):
                    self.assertEqual(self.cmd("trash", "--path", a, "--path", b, "--apply")[0], 130)
                self.assertEqual(len(n), 1)
                self.assertTrue(os.path.exists(b))

    def test_app_that_owns_the_cache_is_checked(self):
        """trash 也要檢查擁有這個快取的程式，使用者沒有指定名稱也一樣。"""
        rel = "Library/Caches/Google/Chrome" if IS_MAC else ".cache/google-chrome"
        self.file(rel + "/x")
        other = os.path.dirname(rel) + "/some-app" if not IS_MAC else "Library/Caches/some-app"
        self.file(other + "/x")
        for p, name in ((rel, "chrome"), (other, "some-app")):
            with mock.patch("pcclib.delete.list_procs", return_value=[Proc(pid=99999999, ppid=1, uid=0, name=name, exe="/opt/x/" + name, cmd=[name], start=0.0, rss=0)]):
                self.assertEqual(self.cmd("trash", "--path", self.path(p), "--apply")[0], 3)
            self.assertTrue(os.path.exists(self.path(p, "x")))

    def test_not_moved_when_the_log_cannot_be_written(self):
        p = self.file("Downloads/a")
        with mock.patch("pcclib.trash.log_action", side_effect=OSError(28, "No space left on device")):
            self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 1)
        self.assertTrue(os.path.exists(p))

    def test_mixed_paths(self):
        a, b = self.file("Downloads/a"), self.file(".ssh/id")
        code, _, _ = self.cmd("trash", "--path", a, "--path", b, "--apply")
        self.assertEqual(code, 2)
        self.assertFalse(os.path.exists(a))
        self.assertTrue(os.path.exists(b))
        self.assertEqual([x["result"] for x in self.actions()], ["done", "skipped"])

    def test_special_files_are_refused(self):
        os.mkdir(self.path("Downloads"))
        os.mkfifo(self.path("Downloads/pipe"))
        self.assertEqual(self.cmd("trash", "--path", self.path("Downloads/pipe"), "--apply")[0], 2)
        self.assertTrue(os.path.lexists(self.path("Downloads/pipe")))


if __name__ == "__main__":
    unittest.main()
