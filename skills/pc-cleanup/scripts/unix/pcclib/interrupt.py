"""中斷訊號（Ctrl+C、kill、關掉終端機）。

平常收到就記下來並丟出 KeyboardInterrupt。hold() 裡面只記下來：刪除或搬移途中由迴圈自己檢查並停下，確保「已經做了的」一定算進去、寫進紀錄。
刪除與搬移都在 hold() 裡，進去之前收到過中斷就不能開始：例外可能被吞掉（例如剛好在 __del__ 裡丟出，Python 只會印出來），記號不會。
"""
from __future__ import annotations

import contextlib
import signal

_held, _hit = 0, False


def _handler(_sig, _frame) -> None:
    global _hit
    _hit = True
    if not _held:
        raise KeyboardInterrupt


def install() -> None:
    global _hit
    _hit = False
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(s) != signal.SIG_IGN:  # 用 nohup 執行時 SIGHUP 本來就忽略，維持原樣
            signal.signal(s, _handler)


def hit() -> bool:
    """收到過中斷。只要收到就一直是 True：處理多個項目的迴圈每一項開始前都要檢查，不能再開始下一項。"""
    return _hit


@contextlib.contextmanager
def hold():
    global _held
    _held += 1
    try:
        if _hit:
            raise KeyboardInterrupt
        yield
    finally:
        _held -= 1
