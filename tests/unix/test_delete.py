"""clear-folder、clean-old-files、trash。"""
from __future__ import annotations

import os
import stat
import subprocess
import sys
import time
import unittest
from unittest import mock
from urllib.parse import unquote_to_bytes

from helper import IS_LINUX, IS_MAC, Base, as_root

from pcclib import delete, trash
from pcclib.common import PccError
from pcclib.fsutil import MountTable
from pcclib.guard import CLEAR, Guard, Target
from pcclib.procs import Proc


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
        self.file(".cache/other/keep")
        size = os.stat(p).st_blocks * 512
        code, out, _ = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--label", "pip", "--apply")
        self.assertEqual(code, 0, out)
        self.assertEqual(os.listdir(self.path(".cache/pip")), [])
        self.assertTrue(os.path.exists(self.path(".cache/other/keep")))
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
        real = os.path.join(self.home, ".cache", "moved")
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
        self.file(".cache/other/keep")
        os.rename(self.path(".cache/pip"), self.path(".cache/real"))
        os.symlink(self.path(".cache/real"), self.path(".cache/pip"))
        real_sweep = delete.sweep

        def evil(target, mounts, apply, *a, **kw):
            r = real_sweep(target, mounts, apply, *a, **kw)
            if not apply:
                os.unlink(self.path(".cache/pip"))
                os.symlink(self.path(".cache/other"), self.path(".cache/pip"))
            return r

        with mock.patch("pcclib.delete.sweep", evil):
            code, _, err = self.cmd("clear-folder", "--path", self.path(".cache/pip"), "--apply")
        self.assertEqual(code, 2)
        self.assertIn("changed", err)
        self.assertTrue(os.path.exists(self.path(".cache/other/keep")))
        self.assertTrue(os.path.exists(self.path(".cache/real/sub/a")))

    def test_other_file_system_is_not_entered(self):
        t = self.target()
        t.fs_dev += 1
        r = delete.sweep(t, MountTable.load(), True)
        self.assertTrue(os.path.exists(self.path(".cache/pip/sub/a")))
        self.assertEqual(len(r.failed), 1)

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


class CleanOldFiles(Base):
    """剛建立的檔案 ctime 是現在，所以用調整時鐘的方式模擬「10 天後」。"""

    def later(self, days: float):
        now = time.time() + days * 86400
        return mock.patch("pcclib.delete.time.time", return_value=now)

    def test_only_old_files(self):
        self.file(".cache/t/old", days_old=30)
        self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/t"), "--apply")[0], 0)
        # mtime 很舊、但剛放進來（ctime 是現在）：保留
        self.assertTrue(os.path.exists(self.path(".cache/t/old")))
        self.file(".cache/t/d/new")
        os.symlink(self.home, self.path(".cache/t/link"))
        os.makedirs(self.path(".cache/t/empty"))
        with self.later(10):
            os.utime(self.path(".cache/t/d/new"), (time.time(), time.time() + 9 * 86400))
            before = self.tree()
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/t"), "--older-than-days", "7")[0], 0)
            self.assertEqual(self.tree(), before | {k: v for k, v in self.tree().items() if k.startswith(self.session())})
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/t"), "--older-than-days", "7", "--exclude-top-level", "emp*", "--apply")[0], 0)
        self.assertEqual(sorted(os.listdir(self.path(".cache/t"))), ["d", "empty", "link"])
        a = self.actions()[-1]
        with open(os.path.join(self.session(), a["evidence"]), encoding="utf-8") as f:
            self.assertRegex(f.read(), r"DELETED\t\d+\t.*/old\n")

    def test_empty_old_folders_are_removed(self):
        self.file(".cache/t/a/b/c")
        with self.later(10):
            self.cmd("clean-old-files", "--path", self.path(".cache/t"), "--apply")
        self.assertEqual(os.listdir(self.path(".cache/t")), [])

    def test_personal_folder_is_refused(self):
        self.file("Downloads/a")
        with self.later(100):
            self.assertEqual(self.cmd("clean-old-files", "--path", self.path("Downloads"), "--apply")[0], 2)
        self.assertTrue(os.path.exists(self.path("Downloads/a")))

    def test_negative_days(self):
        self.assertEqual(self.cmd("clean-old-files", "--path", self.path(".cache/t"), "--older-than-days", "-1")[0], 2)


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
        os.symlink(self.path("Documents"), self.path("link"))
        self.assertEqual(self.cmd("trash", "--path", self.path("link"), "--apply")[0], 0)
        self.assertFalse(os.path.lexists(self.path("link")))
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

        def evil(target, mounts):
            os.rename(p, p + ".old")
            self.file("Downloads/a", 1)
            return real(target, mounts)

        with mock.patch("pcclib.trash.move_to_trash", evil):
            self.assertEqual(self.cmd("trash", "--path", p, "--apply")[0], 1)
        self.assertEqual(os.path.getsize(p), 1)

    def test_mixed_paths(self):
        a, b = self.file("Downloads/a"), self.file(".ssh/id")
        code, _, _ = self.cmd("trash", "--path", a, "--path", b, "--apply")
        self.assertEqual(code, 2)
        self.assertFalse(os.path.exists(a))
        self.assertTrue(os.path.exists(b))
        self.assertEqual([x["result"] for x in self.actions()], ["done", "skipped"])

    def test_special_files_are_refused(self):
        os.mkfifo(self.path("pipe"))
        self.assertEqual(self.cmd("trash", "--path", self.path("pipe"), "--apply")[0], 2)
        self.assertTrue(os.path.lexists(self.path("pipe")))


if __name__ == "__main__":
    unittest.main()
