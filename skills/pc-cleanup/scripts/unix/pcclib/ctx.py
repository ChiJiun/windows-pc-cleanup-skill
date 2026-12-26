"""各掃描共用的環境：掛載點、外部指令、程序清單（需要時才讀，只讀一次）。"""
from __future__ import annotations

import os
from functools import cached_property

from .common import home_dir
from .fsutil import MountTable, ResolveError, resolve_local
from .guard import Guard
from .procs import Proc, Usage, list_procs
from .runcmd import Runner


class Ctx:
    def __init__(self, session: str | None = None):
        self.session = session
        self.home = home_dir()
        self.mounts = MountTable.load()
        self.runner = Runner(self.mounts)

    @cached_property
    def procs(self) -> list[Proc]:
        try:
            return list_procs(self.runner)
        except OSError:
            return []

    @cached_property
    def usage(self) -> Usage:
        return Usage(self.procs, self.runner)

    @cached_property
    def guard(self) -> Guard:
        return Guard(self.mounts, self.session)

    def real(self, path: str) -> str | None:
        """實際位置；不存在、讀不到或不在本機檔案系統時回傳 None。"""
        try:
            return resolve_local(path, self.mounts)
        except (ResolveError, KeyError):
            return None

    def isdir(self, path: str) -> bool:
        real = self.real(path)
        return bool(real) and os.path.isdir(real)

    def drive_of(self, real: str) -> str:
        return self.mounts.find(real).point
