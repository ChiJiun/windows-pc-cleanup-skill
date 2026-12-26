#!/usr/bin/env python3
"""電腦清理（Linux／macOS）的單一進入點：python3 pc_cleanup.py <子命令> ...

只用 Python 3.9 以上的標準函式庫。掃描一律唯讀；清理類子命令預設試跑，加 --apply 才執行。
"""
import sys

if sys.version_info < (3, 9):
    sys.exit("Python 3.9 or later is required / 需要 Python 3.9 以上")
if not (sys.platform.startswith("linux") or sys.platform == "darwin"):
    sys.exit("Linux and macOS only; use the PowerShell scripts on Windows / 只支援 Linux 與 macOS，Windows 請用 PowerShell 腳本")

# 掃描是唯讀的：連自己的 __pycache__ 也不寫進 skill 資料夾
sys.dont_write_bytecode = True

from pcclib.cli import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
