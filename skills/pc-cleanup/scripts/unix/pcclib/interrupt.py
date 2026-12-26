"""中斷訊號（Ctrl+C、kill、關掉終端機）。

平常收到就丟出 KeyboardInterrupt。hold() 裡面只記下來：刪除或搬移途中由迴圈自己檢查並停下，確保「已經做了的」一定算進去、寫進紀錄。
"""
from __future__ import annotations

import contextlib
import signal

_held, _hit = 0, False


def _handler(_sig, _frame) -> None:
    global _hit
    if not _held:
        raise KeyboardInterrupt
    _hit = True


def install() -> None:
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(s) != signal.SIG_IGN:  # 用 nohup 執行時 SIGHUP 本來就忽略，維持原樣
            signal.signal(s, _handler)


def hit() -> bool:
    """hold() 期間收到過中斷。"""
    return _hit


@contextlib.contextmanager
def hold():
    global _held, _hit
    if not _held:
        _hit = False
    _held += 1
    try:
        yield
    finally:
        _held -= 1
