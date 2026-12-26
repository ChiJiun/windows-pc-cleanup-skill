"""掛載點、路徑解析、大小計算、外部指令、程序清單的解析。"""
from __future__ import annotations

import base64
import os
import sys
import time
import unittest
from unittest import mock

from helper import IS_LINUX, Base

from pcclib import common, fsutil, meminfo, procs, runcmd
from pcclib.fsutil import Mount, MountTable

MOUNTINFO = (
    "22 1 8:2 / / rw,relatime shared:1 - ext4 /dev/sda2 rw\n"
    "30 22 0:25 / /proc rw - proc proc rw\n"
    "31 22 0:40 / /mnt/c rw - 9p C:\\134 rw\n"
    "32 22 0:41 / /mnt/my\\040share rw - cifs //server/x rw\n"
    "33 22 8:2 /srv/data /data rw - ext4 /dev/sda2 rw\n"
    "34 22 0:50 / /home/u/remote rw - fuse.sshfs h:/ rw\n"
    "35 22 0:51 / /net/nfs rw - nfs4 h:/ rw\n")
MAC_MOUNT = (
    "/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\n"
    "devfs on /dev (devfs, local, nobrowse)\n"
    "/dev/disk3s5 on /System/Volumes/Data (apfs, local, journaled, nobrowse, protect)\n"
    "map auto_home on /System/Volumes/Data/home (autofs, automounted, nobrowse)\n"
    "//u@server/share (x) on /Volumes/share (x) (smbfs, nodev, nosuid, mounted by u)\n")


class Mounts(Base):
    def test_mountinfo(self):
        t = MountTable(fsutil.parse_mountinfo(MOUNTINFO))
        for p, local in (("/", True), ("/data/x", True), ("/proc/1", False), ("/mnt/c/Users", False), ("/mnt/my share/x", False), ("/home/u/remote/x", False), ("/home/u", True), ("/net/nfs", False)):
            self.assertEqual(t.find(p).local, local if IS_LINUX else t.find(p).local, p)
        self.assertTrue(t.is_point("/mnt/my share"))
        self.assertFalse(t.is_point("/mnt"))
        self.assertEqual(sorted(t.inside("/mnt")), ["/mnt/c", "/mnt/my share"])
        if IS_LINUX:
            self.assertEqual(t.aliases("/data/x"), ["/srv/data/x"])
            self.assertEqual(t.aliases("/srv/data/x"), ["/data/x"])

    def test_mac_mount(self):
        ms = fsutil.parse_mac_mount(MAC_MOUNT)
        self.assertEqual([m.fstype for m in ms], ["apfs", "devfs", "apfs", "autofs", "smbfs"])
        self.assertEqual(ms[4].point, "/Volumes/share (x)")
        with mock.patch("pcclib.fsutil.IS_MAC", True):
            self.assertEqual([m.local for m in ms], [True, False, True, False, False])
            self.assertTrue(MountTable(ms).is_point("/system/volumes/DATA"))  # 不分大小寫

    def test_resolve_stops_before_network(self):
        t = MountTable([*MountTable.load().mounts, Mount(self.path("net"), "nfs")])
        os.symlink(self.path("net/x"), self.path("l"))
        for p in ("net", "l", "net/../net/x"):
            with self.assertRaises(fsutil.ResolveError) as cm:
                fsutil.resolve_local(self.path(p), t)
            self.assertEqual(cm.exception.code, "not-local")

    def test_resolve(self):
        t = MountTable.load()
        self.file("a/b/c")
        os.symlink("../a", self.path("a/up"))
        os.symlink("loop", self.path("loop"))
        self.assertEqual(fsutil.resolve_local(self.path("a/up/b/c"), t), self.path("a/b/c"))
        for p, code in (("loop", "loop"), ("none/x", "missing"), ("a/b/c/d", "missing")):
            with self.assertRaises(fsutil.ResolveError) as cm:
                fsutil.resolve_local(self.path(p), t)
            self.assertEqual(cm.exception.code, code, p)


class Sizes(Base):
    def test_hard_links_and_sparse_files(self):
        a = self.file("d/a", 100_000)
        os.link(a, self.path("d/b"))
        c = self.file("d/c", 100_000)
        os.link(c, self.path("outside"))
        with open(self.path("d/sparse"), "wb") as f:
            f.truncate(50 << 20)
        tally, _ = fsutil.measure(self.path("d"), MountTable.load())
        one = os.stat(a).st_blocks * 512
        self.assertEqual(tally.files, 4)
        self.assertEqual(tally.bytes - os.stat(self.path("d/sparse")).st_blocks * 512, one * 2)  # a、b 只算一次
        self.assertEqual(tally.shared, one)  # c 在別處還有連結
        self.assertEqual(tally.reclaimable, tally.bytes - one)

    def test_links_and_mounts_are_not_followed(self):
        self.file("big/x", 1 << 20)
        self.file("d/m/x", 1 << 20)
        self.file("d/a", 10)
        os.symlink(self.path("big"), self.path("d/link"))
        t = MountTable([*MountTable.load().mounts, Mount(self.path("d/m"), "ext4")])
        tally, st = fsutil.measure(self.path("d"), t)
        self.assertEqual((tally.files, st.links, st.mounts), (1, 1, 1))

    def test_unreadable_is_counted(self):
        self.file("d/x/y")
        os.chmod(self.path("d/x"), 0)
        self.addCleanup(os.chmod, self.path("d/x"), 0o700)
        _, st = fsutil.measure(self.path("d"), MountTable.load())
        self.assertEqual((st.errors, st.samples), (1, [self.path("d/x")]))

    def test_disks_has_root(self):
        self.assertEqual(fsutil.disks(MountTable.load())[0]["Drive"], "/")


class Text(Base):
    def test_strange_names_in_output_and_json(self):
        raw = os.fsdecode(b"a\xff\nb")
        self.assertEqual(common.printable(raw), "a\\xff\\nb")
        self.assertEqual(common.printable("x\u202egnp.exe\x1b[2J"), "x\\u202egnp.exe\\x1b[2J")
        s = self.session()
        common.save_json(s, "x.json", {"Path": raw, "Bad": "\ud800"})
        x = self.load("x.json")
        self.assertEqual(x["Path"], "a\\xff\nb")
        self.assertEqual(base64.b64decode(x["PathBytesBase64"]), b"a\xff\nb")

    def test_log_action_repairs_cut_line(self):
        s = self.session()
        with open(os.path.join(s, "actions.jsonl"), "w") as f:
            f.write('{"cut')
        common.log_action(s, "c", "a\n中\u2028", target=os.fsdecode(b"\xff"))
        rows, bad = common.read_actions(s)
        self.assertEqual((len(rows), bad), (1, 1))
        self.assertEqual(rows[0]["target"], "\\xff")
        with self.assertRaises(ValueError):
            common.log_action(s, "c", "a", result="wat")

    def test_session_folder_rules(self):
        s = self.session()
        self.assertEqual(os.stat(s).st_mode & 0o777, 0o700)
        self.assertEqual(os.stat(self.path("PCCleanup")).st_mode & 0o777, 0o700)
        os.symlink(s, self.path("link"))
        for bad in (self.path("link"), self.path("none"), __file__):
            self.assertEqual(self.run_cli("scan-startup", "--session-dir", bad)[0], 2)
        os.chmod(s, 0o777)
        self.assertEqual(self.run_cli("scan-startup", "--session-dir", s)[0], 2)


class Commands(Base):
    def tool(self, name: str, body: str, mode: int = 0o755) -> str:
        d = os.path.join(self.tmp, "bin")
        os.makedirs(d, exist_ok=True)
        p = os.path.join(d, name)
        with open(p, "w") as f:
            f.write("#!/bin/sh\n" + body)
        os.chmod(p, mode)
        return d

    def test_only_absolute_path_entries(self):
        d = self.tool("pcc-x", "echo hi")
        old = os.getcwd()
        os.chdir(d)
        self.addCleanup(os.chdir, old)
        for path in ("", ".", "bin", ":" + "x"):
            self.assertIsNone(runcmd.Runner(MountTable.load(), path).find("pcc-x"))
        self.assertEqual(runcmd.Runner(MountTable.load(), d).run(["pcc-x"]).out, "hi\n")

    def test_not_local_or_writable_by_others(self):
        d = self.tool("pcc-x", "echo hi")
        t = MountTable([*MountTable.load().mounts, Mount(d, "9p")])
        self.assertIsNone(runcmd.Runner(t, d).find("pcc-x"))
        self.tool("pcc-x", "echo hi", 0o777)
        r = runcmd.Runner(MountTable.load(), d)
        self.assertEqual(r.run(["pcc-x"]).reason, "not-allowed")
        self.assertEqual(r.skipped[0]["Reason"], "world-writable")

    def test_no_shell_fixed_locale_and_timeout(self):
        d = self.tool("pcc-x", 'echo "$1|$LC_ALL|$(pwd)"; cat\n')
        r = runcmd.Runner(MountTable.load(), d)
        self.assertEqual(r.run(["pcc-x", "; echo $HOME"]).out, "; echo $HOME|C|/\n")
        self.tool("pcc-slow", "sleep 30 & sleep 30")
        t0 = time.monotonic()
        self.assertEqual(r.run(["pcc-slow"], timeout=0.5).reason, "timeout")
        self.assertLess(time.monotonic() - t0, 10)
        self.assertEqual(r.run(["pcc-none"]).reason, "not-found")


class Processes(Base):
    def test_list_contains_self(self):
        ps = procs.list_procs(runcmd.Runner(MountTable.load()))
        me = next(p for p in ps if p.pid == os.getpid())
        self.assertGreater(me.rss, 1 << 20)
        self.assertEqual(me.ppid, os.getppid())
        self.assertIn("unittest", str(me.cmd) + " ".join(sys.argv) + "unittest")
        self.assertLess(abs(time.time() - me.start), 86400)

    def test_root_app(self):
        P = procs.Proc
        a = [P(1, 0, 0, "systemd", start=1), P(10, 1, 1, "code", start=2), P(11, 10, 1, "bash", start=3), P(12, 11, 1, "node", start=4), P(20, 1, 1, "zsh", start=2), P(21, 20, 1, "vim", start=3),
             P(30, 31, 1, "x", start=1), P(31, 1, 1, "y", start=100)]
        procs.assign_roots(a)
        self.assertEqual({p.pid: p.root.pid for p in a}, {1: 1, 10: 10, 11: 10, 12: 10, 20: 20, 21: 21, 30: 30, 31: 31})  # 30：父 PID 比自己晚啟動，是重複使用的編號

    def test_running_matches_names(self):
        P = procs.Proc
        a = [P(5, 1, 1, "Google Chrome Helper", exe="/Applications/Google Chrome.app/Contents/Frameworks/x/Helper"), P(6, 1, 1, "averyveryverylo", exe=""), P(7, 1, 1, "python3", cmd=["/x/bin/mytool", "a"])]
        self.assertEqual(procs.running(a, ["google chrome", "firefox"]), ["google chrome"])
        self.assertEqual(procs.running(a, ["Google Chrome.app"]), ["Google Chrome.app"])
        self.assertEqual(procs.running(a, ["mytool"]), ["mytool"])
        if IS_LINUX:
            self.assertEqual(procs.running(a, ["averyveryverylongname"]), ["averyveryverylongname"])
        self.assertEqual(procs.running(a, ["chrome"]), [])

    def test_ps_time(self):
        self.assertEqual(procs._parse_time("01:02.50"), 62.5)
        self.assertEqual(procs._parse_time("2-01:00:00"), 2 * 86400 + 3600)
        self.assertEqual(procs._parse_time("?"), 0)

    def test_memory_parsers(self):
        self.assertEqual(meminfo.parse_meminfo("MemTotal:  10 kB\nHugePages_Total: 0\n"), {"MemTotal": 10240})
        v = meminfo.parse_vm_stat('Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free:      10.\n"Translation faults":  5.\nFile-backed pages: 2.\n')
        self.assertEqual((v["pages free"], v["file-backed pages"]), (163840, 32768))
        self.assertEqual(meminfo.parse_swapusage("total = 2048.00M  used = 1.50G  free = 1.00K  (encrypted)"), (2048 << 20, 1536 << 20))
        m = meminfo.read_memory(runcmd.Runner(MountTable.load()))
        self.assertGreater(m["ramTotalBytes"], 1 << 28)
        self.assertGreater(m["ramTotalBytes"], m["ramAvailableBytes"])
        self.assertGreater(m["ramAvailableBytes"], 0)


if __name__ == "__main__":
    unittest.main()
