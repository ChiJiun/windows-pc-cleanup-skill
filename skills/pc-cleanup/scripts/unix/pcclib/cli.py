"""命令列：子命令、共用參數與結束代碼。

結束代碼：0 成功；1 部分完成或失敗；2 用法錯誤，或安全規則拒絕；3 相關程式正在執行，已中止。
"""
from __future__ import annotations

import argparse
import signal
import sys

from . import VERSION
from .common import RESULTS, REVERSIBLE, PccError, create_session, is_root, log_action, now_iso, open_session, out, printable, save_json, setup_stdio
from .delete import clean_old_files, clear_folder
from .fsutil import MountTable, disable_dataless_download, disks
from .health import health_check
from .i18n import LANGS, detect, get_lang, msg, set_lang
from .report import build_report
from .scan_dev import scan_dev
from .scan_large import scan_large
from .scan_memory import scan_memory
from .scan_overview import measure_free, scan_overview
from .scan_startup import scan_startup
from .scan_system import scan_system
from .scan_targets import scan_targets
from .trash import trash


def new_session(args, _session) -> int:
    path = create_session(args.root)
    save_json(path, "baseline.json", {"createdAt": now_iso(), "skillVersion": VERSION, "lang": get_lang(), "isAdmin": is_root(), "drives": disks(MountTable.load())})
    print(path.encode("utf-8", "surrogateescape").decode("utf-8", "backslashreplace"))
    return 0


def log(args, session: str) -> int:
    log_action(session, args.category, args.action, args.target, args.logged_command, args.bytes_freed, args.result, args.reversible, args.undo_hint, args.evidence, args.note)
    out(msg("已記錄。", "Logged."))
    return 0


def _positive(s: str) -> int:
    n = int(s)
    if n < 0:
        raise argparse.ArgumentTypeError("must not be negative")
    return n


def build_parser() -> argparse.ArgumentParser:
    top = argparse.ArgumentParser(prog="pc_cleanup.py", description=msg("電腦清理（Linux／macOS）。掃描唯讀；清理預設試跑，加 --apply 才執行。", "PC cleanup for Linux and macOS. Scans are read-only; cleanup is a dry run unless --apply is given."), allow_abbrev=False)
    top.add_argument("--version", action="version", version=VERSION)
    subs = top.add_subparsers(dest="cmd", required=True, metavar="<command>")

    def sub(name: str, func, text: str, session: str = "required") -> argparse.ArgumentParser:
        p = subs.add_parser(name, help=text, description=text, allow_abbrev=False)
        p.set_defaults(func=func, session_mode=session)
        p.add_argument("--lang", choices=LANGS)
        if session != "none":
            p.add_argument("--session-dir", required=session == "required", metavar="DIR", help=msg("new-session 建立的資料夾", "folder created by new-session"))
        return p

    p = sub("new-session", new_session, msg("建立工作階段資料夾，印出它的路徑", "create a session folder and print its path"), "none")
    p.add_argument("--root", metavar="DIR", help=msg("放工作階段的資料夾（預設 ~/PCCleanup）", "parent folder for sessions (default ~/PCCleanup)"))

    p = sub("scan-overview", scan_overview, msg("系統概況與磁碟空間", "system overview and disk space"))
    p.add_argument("--top", type=_positive, default=15)

    p = sub("scan-cleanup-targets", scan_targets, msg("快取、暫存、垃圾桶與 Docker 的大小", "size of caches, temp files, Trash and Docker"))
    p.add_argument("--older-than-days", type=_positive, default=7)
    p.add_argument("--min-size-mb", type=_positive, default=50, help=msg("其他程式的快取小於這個大小時只算合計", "smaller caches of other apps are only added up"))
    p.add_argument("--top", type=_positive, default=20)
    p.add_argument("--tool-queries", action="store_true", help=msg("執行 pip、npm、go 等工具查實際快取位置；這些工具可能寫自己的紀錄檔", "run pip, npm, go etc. to find the real cache location; these tools may write their own logs"))

    p = sub("scan-large-items", scan_large, msg("大型檔案與資料夾", "large files and folders"))
    p.add_argument("--roots", nargs="+", metavar="DIR")
    p.add_argument("--min-size-mb", type=_positive, default=200)
    p.add_argument("--max-depth", type=_positive, default=4)
    p.add_argument("--max-seconds", type=_positive, default=600)
    p.add_argument("--top", type=_positive, default=40)

    p = sub("scan-dev-artifacts", scan_dev, msg("開發產物、AI 工具暫存與大型映像檔", "dev artifacts, AI tool temp and large images"))
    p.add_argument("--roots", nargs="+", metavar="DIR")
    p.add_argument("--max-depth", type=_positive, default=10)
    p.add_argument("--max-seconds", type=_positive, default=600)
    p.add_argument("--recent-hours", type=_positive, default=24)
    p.add_argument("--min-item-mb", type=_positive, default=10)
    p.add_argument("--min-image-mb", type=_positive, default=500)
    p.add_argument("--min-archive-mb", type=_positive, default=1024)
    p.add_argument("--top", type=_positive, default=40)

    sub("scan-system-items", scan_system, msg("系統層項目（只列出大小與官方指令）", "system items (size and official commands only)"))
    sub("scan-startup", scan_startup, msg("自動啟動項目與排程", "startup items and scheduled tasks"))

    p = sub("scan-memory", scan_memory, msg("記憶體用量依程式彙總", "memory use by app"))
    p.add_argument("--sample-seconds", type=_positive, default=0, help=msg("間隔幾秒取樣兩次，找出持續成長的程式", "sample twice this many seconds apart to find growing apps"))
    p.add_argument("--top", type=_positive, default=20)

    p = sub("health-check", health_check, msg("軟硬體健康檢查", "hardware and software health check"))
    p.add_argument("--sample-seconds", type=_positive, default=3)

    def cleaning(p: argparse.ArgumentParser) -> None:
        p.add_argument("--process-names", action="append", metavar="NAMES", help=msg("相關程式的名稱（可用逗號分隔、可重複）；正在執行就中止", "related app names (comma separated, repeatable); abort if any is running"))
        p.add_argument("--allow-git-repos", action="store_true", help=msg("使用者確認裡面的 git 專案都不需要後才加", "only after the user confirms the git repositories inside are not needed"))
        p.add_argument("--apply", action="store_true", help=msg("實際執行；沒有加就是試跑", "actually do it; without it this is a dry run"))

    p = sub("clear-folder", clear_folder, msg("清空一個快取資料夾的內容（永久刪除）", "empty one cache folder (permanent)"))
    p.add_argument("--path", required=True)
    p.add_argument("--label", default="")
    cleaning(p)

    p = sub("clean-old-files", clean_old_files, msg("刪除快取或暫存資料夾裡的舊檔（永久刪除）", "delete old files in a cache or temp folder (permanent)"))
    p.add_argument("--path", required=True)
    p.add_argument("--older-than-days", type=_positive, default=7)
    p.add_argument("--exclude-top-level", action="append", metavar="NAMES", help=msg("第一層要保留的名稱（可用 * 萬用字元與逗號）", "first-level names to keep (* wildcards and commas allowed)"))
    cleaning(p)

    p = sub("trash", trash, msg("移到垃圾桶（可還原）", "move to the Trash (can be restored)"))
    p.add_argument("--path", required=True, action="append", help=msg("可重複", "repeatable"))
    cleaning(p)

    sub("measure-free", measure_free, msg("各磁碟的可用空間", "free space of each disk"), "optional")

    p = sub("log-action", log, msg("記錄一個由使用者或其他工具執行的動作", "log an action done by the user or another tool"))
    p.add_argument("--category", required=True)
    p.add_argument("--action", required=True)
    p.add_argument("--target", default="")
    p.add_argument("--command", dest="logged_command", default="")
    p.add_argument("--bytes-freed", type=_positive, default=0)
    p.add_argument("--result", choices=RESULTS, default="done")
    p.add_argument("--reversible", choices=REVERSIBLE, default="no")
    p.add_argument("--undo-hint", default="")
    p.add_argument("--evidence", default="")
    p.add_argument("--note", default="")

    p = sub("build-report", build_report, msg("產生 HTML 報告", "build the HTML report"))
    p.add_argument("--title", default="")
    return top


def _pre_scan(argv: list[str], name: str) -> str | None:
    """說明文字也要用對語言，所以在正式解析之前先看 --lang 與 --session-dir。"""
    for i, a in enumerate(argv):
        if a == name and i + 1 < len(argv):
            return argv[i + 1]
        if a.startswith(name + "="):
            return a[len(name) + 1:]
    return None


def _interrupt(_sig, _frame) -> None:
    raise KeyboardInterrupt


def main(argv: list[str] | None = None) -> int:
    setup_stdio()
    argv = sys.argv[1:] if argv is None else argv
    set_lang(detect(_pre_scan(argv, "--lang"), _pre_scan(argv, "--session-dir")))
    args = build_parser().parse_args(argv)
    signal.signal(signal.SIGTERM, _interrupt)
    try:
        disable_dataless_download()
        session = open_session(args.session_dir) if args.session_mode != "none" and args.session_dir else None
        return args.func(args, session)
    except PccError as e:
        print(printable(str(e)), file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print(msg("已中斷。", "Interrupted."), file=sys.stderr)
        return 130
    except OSError as e:
        print(printable(msg(f"發生錯誤：{e}", f"Error: {e}")), file=sys.stderr)
        return 1
