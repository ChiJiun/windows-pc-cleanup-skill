"""執行外部指令：只執行 PATH 裡絕對路徑、位在本機檔案系統的程式；不經 shell；設逾時；固定 LC_ALL=C。"""
from __future__ import annotations

import os
import signal
import stat
import subprocess
from dataclasses import dataclass

from .fsutil import MountTable

# 關閉各工具的自動下載、更新檢查與紀錄檔
_QUIET_ENV = {
    "LC_ALL": "C", "LANG": "C", "GOTOOLCHAIN": "local", "COREPACK_ENABLE_NETWORK": "0", "COREPACK_ENABLE_DOWNLOAD_PROMPT": "0",
    "NPM_CONFIG_UPDATE_NOTIFIER": "false", "NPM_CONFIG_LOGS_MAX": "0", "PIP_DISABLE_PIP_VERSION_CHECK": "1",
    "PYTHONDONTWRITEBYTECODE": "1", "UV_OFFLINE": "1", "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1",
    "SYSTEMD_PAGER": "", "PAGER": "cat", "NO_COLOR": "1",
}
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"


@dataclass
class CmdResult:
    code: int | None      # None：沒有執行、逾時或無法啟動
    out: str = ""
    err: str = ""
    reason: str = ""      # not-found、not-allowed、timeout、error

    @property
    def ok(self) -> bool:
        return self.code == 0


class Runner:
    def __init__(self, mounts: MountTable, path: str | None = None):
        self.mounts = mounts
        self.skipped: list[dict] = []  # 找到了但因安全理由沒有執行的程式
        raw = path if path is not None else os.environ.get("PATH", "")
        # 相對或空白的 PATH 項目會依目前資料夾解析，可能執行到來路不明的程式，一律不用
        self.dirs = []
        for d in raw.split(":") + SYSTEM_PATH.split(":"):
            if d.startswith("/") and d not in self.dirs:
                self.dirs.append(d)

    def _skip(self, name: str, path: str, reason: str) -> None:
        if not any(x["Name"] == name for x in self.skipped):
            self.skipped.append({"Name": name, "Path": path, "Reason": reason})

    def find(self, name: str) -> str | None:
        """在 PATH 的絕對路徑項目裡找程式。

        不在本機檔案系統（例如 WSL 裡的 /mnt/c）、或任何人都能改寫的程式不執行，記在 skipped；不改找後面的同名程式。
        """
        for d in self.dirs:
            full = os.path.join(d, name)
            try:
                if not self.mounts.find(d).local:
                    # 不去碰它（可能是 WSL 裡的 Windows 磁碟或網路磁碟），繼續找本機的同名程式
                    continue
                st = os.stat(full)
                real = os.path.realpath(full)
                parent = os.stat(os.path.dirname(real))
            except (OSError, KeyError):
                continue
            if not stat.S_ISREG(st.st_mode) or not os.access(full, os.X_OK):
                continue
            if not self.mounts.find(real).local:
                self._skip(name, full, "not-local")
                return None
            if st.st_mode & 0o002 or (parent.st_mode & 0o002 and not parent.st_mode & stat.S_ISVTX):
                self._skip(name, full, "world-writable")
                return None
            return full
        return None

    def run(self, argv: list[str], timeout: float = 20, env: dict | None = None) -> CmdResult:
        """執行一個唯讀的查詢。argv[0] 是程式名稱（依 PATH 找）或絕對路徑。逾時或中斷時只結束這裡自己啟動的程序。"""
        exe = argv[0] if argv[0].startswith("/") else self.find(argv[0])
        if not exe:
            why = "not-allowed" if any(x["Name"] == argv[0] for x in self.skipped) else "not-found"
            return CmdResult(None, reason=why)
        full_env = {**os.environ, **_QUIET_ENV, "PATH": ":".join(self.dirs), **(env or {})}
        full_env.pop("LANGUAGE", None)
        try:
            p = subprocess.Popen([exe, *argv[1:]], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 cwd="/", env=full_env, start_new_session=True)
        except OSError as e:
            return CmdResult(None, reason="not-found" if isinstance(e, FileNotFoundError) else "error", err=str(e))
        try:
            o, e = p.communicate(timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as x:  # 指令在自己的 session 裡，收不到 Ctrl+C
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except OSError:
                p.kill()
            p.wait()
            for s in (p.stdout, p.stderr):
                s.close()
            if isinstance(x, KeyboardInterrupt):
                raise
            return CmdResult(None, reason="timeout")
        return CmdResult(p.returncode, os.fsdecode(o), os.fsdecode(e))
