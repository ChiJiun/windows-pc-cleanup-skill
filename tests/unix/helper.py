"""測試共用：假的家目錄、工作階段與在同一個程序裡執行子命令。

所有測試只使用自己建立的暫存資料夾；HOME 與帳號資料裡的家目錄都換成假的，不會碰到真正的家目錄。
"""
from __future__ import annotations

import contextlib
import io
import json
import os
import pwd
import shutil
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.normpath(os.path.join(HERE, "..", "..", "skills", "pc-cleanup", "scripts", "unix"))
sys.path.insert(0, SCRIPTS)
sys.dont_write_bytecode = True

from pcclib import cli, common, i18n, mask  # noqa: E402

IS_MAC, IS_LINUX = common.IS_MAC, common.IS_LINUX
CLEARED = ("XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "TMPDIR", "PCC_LANG", "DOCKER_HOST", "DOCKER_CONTEXT", "GOENV", "CLAUDE_CODE_TMPDIR",
           "PIP_CACHE_DIR", "UV_CACHE_DIR", "npm_config_cache", "NPM_CONFIG_CACHE", "PNPM_HOME", "YARN_CACHE_FOLDER", "YARN_GLOBAL_FOLDER", "CARGO_HOME", "GOCACHE",
           "GOMODCACHE", "GOPATH", "GRADLE_USER_HOME", "HF_HOME", "HF_HUB_CACHE", "HF_XET_CACHE", "HF_ASSETS_CACHE", "HOMEBREW_CACHE", "PLAYWRIGHT_BROWSERS_PATH",
           "XDG_STATE_HOME", "RCLONE_CACHE_DIR", "GNUPGHOME", "PASSWORD_STORE_DIR", "DOCKER_CONFIG", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "RUSTUP_HOME")


class Base(unittest.TestCase):
    maxDiff = None

    def setUp(self) -> None:
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="pcc-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = os.path.join(self.tmp, "home")
        os.mkdir(self.home, 0o700)
        env = {k: v for k, v in os.environ.items() if k not in CLEARED}
        env.update(HOME=self.home, PCC_LANG="en")
        p = mock.patch.dict(os.environ, env, clear=True)
        p.start()
        self.addCleanup(p.stop)
        real = pwd.getpwuid(os.getuid())
        fake = pwd.struct_passwd((real.pw_name, "x", real.pw_uid, real.pw_gid, "", self.home, real.pw_shell))
        q = mock.patch("pwd.getpwuid", return_value=fake)
        q.start()
        self.addCleanup(q.stop)
        mask._rules = None
        i18n.set_lang("en")

    # ---- 建立測試資料 ----

    def path(self, *parts: str) -> str:
        return os.path.join(self.home, *parts)

    def file(self, rel: str, size: int = 5000, days_old: float = 0) -> str:
        p = os.path.join(self.home, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(b"x" * size)
        if days_old:
            t = os.path.getmtime(p) - days_old * 86400
            os.utime(p, (t, t))
        return p

    def tree(self, root: str | None = None) -> dict:
        """整個資料夾的快照：路徑 -> （類型與權限, 大小, 修改時間）。用來確認什麼都沒變。"""
        res = {}
        for d, dirs, files in os.walk(root or self.home):
            for n in dirs + files:
                p = os.path.join(d, n)
                st = os.lstat(p)
                res[p] = (st.st_mode, st.st_size if not os.path.isdir(p) else 0, st.st_mtime_ns)
        return res

    # ---- 執行 ----

    def session(self) -> str:
        if not hasattr(self, "_session"):
            code, out, _ = self.run_cli("new-session")
            self.assertEqual(code, 0)
            self._session = out.strip()
        return self._session

    def run_cli(self, *argv: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch("signal.signal"):
            try:
                code = cli.main(list(argv))
            except SystemExit as e:
                code = e.code if isinstance(e.code, int) else 2
        return code, out.getvalue(), err.getvalue()

    def cmd(self, name: str, *argv: str) -> tuple[int, str, str]:
        return self.run_cli(name, "--session-dir", self.session(), *argv)

    def actions(self, pending: bool = False) -> list[dict]:
        """actions.jsonl 的內容；預設不含 trash 搬移前先寫的 pending。"""
        p = os.path.join(self.session(), "actions.jsonl")
        if not os.path.exists(p):
            return []
        with open(p, encoding="utf-8") as f:
            rows = [json.loads(x) for x in f]
        return [r for r in rows if pending or r["result"] != "pending"]

    def load(self, name: str) -> dict:
        with open(os.path.join(self.session(), name), encoding="utf-8") as f:
            return json.load(f)


@contextlib.contextmanager
def as_root():
    with mock.patch("os.geteuid", return_value=0):
        yield
