"""共用：輸出、大小與時間格式、工作階段資料夾、JSON、actions.jsonl。"""
from __future__ import annotations

import base64
import datetime as dt
import errno
import json
import os
import pwd
import secrets
import socket
import stat
import sys
import unicodedata

from .i18n import msg

IS_MAC = sys.platform == "darwin"
IS_LINUX = sys.platform.startswith("linux")

RESULTS = ("done", "partial", "skipped", "failed", "pending")
REVERSIBLE = ("yes", "recycle-bin", "undo-script", "reinstall", "no")


class PccError(Exception):
    """要直接顯示給使用者的錯誤（結束代碼 2）。"""


# ---- 顯示 ----

def text_safe(s: str) -> str:
    """非 UTF-8 的位元組（Python 用 surrogate 表示）改寫成 \\xNN，讓字串一定能用 UTF-8 寫出。"""
    if s.isascii():
        return s
    try:
        return s.encode("utf-8", "surrogateescape").decode("utf-8", "backslashreplace")
    except UnicodeEncodeError:  # 不是檔名來的 surrogate（例如別人改過的 JSON）
        return s.encode("utf-8", "backslashreplace").decode("utf-8")


def printable(s: str) -> str:
    """給人看的文字：另外把控制字元、換行、雙向排列等看不見的字元寫成跳脫形式，避免檔名偽造輸出或改變終端機狀態。"""
    s = text_safe(str(s))
    if s.isprintable():
        return s
    parts = []
    for ch in s:
        if ch == " " or unicodedata.category(ch) not in ("Cc", "Cf", "Cs", "Zl", "Zp"):
            parts.append(ch)
        elif ch in "\n\r\t":
            parts.append({"\n": "\\n", "\r": "\\r", "\t": "\\t"}[ch])
        else:
            n = ord(ch)
            parts.append("\\x%02x" % n if n < 256 else "\\u%04x" % n if n < 0x10000 else "\\U%08x" % n)
    return "".join(parts)


def out(line: str = "") -> None:
    print(printable(line))


def setup_stdio() -> None:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="backslashreplace")
        except (AttributeError, ValueError):
            pass


def fmt_size(n: float) -> str:
    try:
        n = float(n or 0)
    except OverflowError:  # 被改過的紀錄裡可能有大到不合理的整數
        return "—"
    if n >= 1 << 30:
        return f"{n / (1 << 30):,.2f} GB"
    if n >= 1 << 20:
        return f"{n / (1 << 20):,.1f} MB"
    if n >= 1 << 10:
        return f"{n / (1 << 10):,.0f} KB"
    return f"{n:,.0f} B"


def now_iso() -> str:
    return dt.datetime.now().astimezone().isoformat(timespec="seconds")


def iso(ts: float | None) -> str:
    """檔案時間轉文字；超出範圍的時間（檔案系統允許）回傳空字串。"""
    if not ts:
        return ""
    try:
        return dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")
    except (OverflowError, OSError, ValueError):
        return ""


def pad(s: str, width: int) -> str:
    """依顯示寬度補空白（中文字占兩格）。"""
    s = printable(s)
    w = sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in s)
    return s + " " * max(0, width - w)


# ---- 使用者與電腦 ----

def is_root() -> bool:
    return os.geteuid() == 0


def user_name() -> str:
    try:
        return pwd.getpwuid(os.getuid()).pw_name
    except KeyError:
        return str(os.getuid())


def host_name() -> str:
    return socket.gethostname()


def norm(path: str) -> str:
    """整理絕對路徑。os.path.normpath 會保留開頭的兩個斜線（//home/x），比對與往上找時會出錯，這裡一律收成一個。"""
    return "/" + os.path.normpath(path).lstrip("/")


def home_dir() -> str:
    """目前使用者的家目錄：優先用 HOME（必須是絕對路徑），沒有時查帳號資料。"""
    h = os.environ.get("HOME", "")
    if h.startswith("/") and h.strip("/"):
        return norm(h)
    try:
        return norm(pwd.getpwuid(os.getuid()).pw_dir)
    except KeyError:
        raise PccError(msg("找不到家目錄（沒有 HOME，也查不到帳號資料）", "Home directory not found (no HOME and no account entry)"))


def env_path(name: str) -> str | None:
    """環境變數裡的絕對路徑；沒有設定或不是絕對路徑時回傳 None（XDG 規格也要求忽略相對路徑）。"""
    v = os.environ.get(name, "")
    return norm(v) if v.startswith("/") and "\0" not in v else None


# ---- JSON 與檔案寫入 ----

def json_ready(obj):
    """轉成可安全寫成 JSON 的內容。路徑含非 UTF-8 位元組時，另外附上 <欄位>BytesBase64 保留原始內容。"""
    if isinstance(obj, str):
        return text_safe(obj)
    if isinstance(obj, dict):
        res = {}
        for k, v in obj.items():
            res[text_safe(str(k))] = json_ready(v)
            if isinstance(v, str) and str(k).endswith(("Path", "path")) and text_safe(v) != v:
                res[f"{k}BytesBase64"] = base64.b64encode(os.fsencode(v)).decode("ascii")
        return res
    if isinstance(obj, (list, tuple, set)):
        return [json_ready(x) for x in obj]
    return obj


def write_private(path: str, data: bytes) -> None:
    """寫入工作階段裡的檔案：先寫暫存檔再改名（目標若是符號連結，換掉的是連結本身）。權限 600。"""
    tmp = f"{path}.{secrets.token_hex(4)}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def save_json(session: str, name: str, obj) -> None:
    data = json.dumps(json_ready(obj), ensure_ascii=False, indent=2)
    write_private(os.path.join(session, name), data.encode("utf-8"))


def read_json(session: str, name: str):
    """讀不到或內容不完整時回傳 None（報告會略過那一段）。"""
    try:
        with open(os.path.join(session, name), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


# ---- 工作階段 ----

def open_session(path: str | None) -> str:
    """檢查工作階段資料夾：必須是自己擁有、其他人不能寫入的真實資料夾（不是符號連結）。"""
    if not path:
        raise PccError(msg("需要 --session-dir。請先執行 new-session 取得工作階段資料夾。",
                           "--session-dir is required. Run new-session first to create a session folder."))
    path = norm(os.path.abspath(path))
    try:
        st = os.lstat(path)
    except OSError as e:
        raise PccError(msg(f"找不到工作階段資料夾 {path}（{e.strerror}）。請先執行 new-session。",
                           f"Session folder {path} not found ({e.strerror}). Run new-session first."))
    if not stat.S_ISDIR(st.st_mode):
        raise PccError(msg(f"工作階段位置不是資料夾（符號連結也不接受）：{path}", f"Session path is not a real folder (links are not accepted): {path}"))
    if st.st_uid != os.geteuid() or st.st_mode & 0o022:
        raise PccError(msg(f"工作階段資料夾必須屬於目前使用者，而且其他人不能寫入：{path}",
                           f"The session folder must belong to you and must not be writable by others: {path}"))
    return path


def create_session(root: str | None = None) -> str:
    root = norm(os.path.abspath(root)) if root else os.path.join(home_dir(), "PCCleanup")
    try:
        os.mkdir(root, 0o700)
    except FileExistsError:
        pass
    open_session(root)
    base = os.path.join(root, dt.datetime.now().strftime("%Y%m%d-%H%M%S"))
    for i in range(1, 100):
        path = base if i == 1 else f"{base}-{i}"
        try:
            os.mkdir(path, 0o700)
            os.chmod(path, 0o700)  # 不受 umask 影響
            return path
        except FileExistsError:
            continue
    raise PccError(msg("無法建立工作階段資料夾", "Could not create a session folder"))


# ---- actions.jsonl ----

def log_action(session: str, category: str, action: str, target: str = "", command: str = "", bytes_freed: int = 0,
               result: str = "done", reversible: str = "no", undo_hint: str = "", evidence: str = "", note: str = "") -> None:
    """加一筆紀錄。欄位和 Windows 版的 Write-PccAction 相同。"""
    if result not in RESULTS or reversible not in REVERSIBLE:
        raise ValueError((result, reversible))
    entry = {
        "time": now_iso(), "category": category, "action": action, "target": target, "command": command,
        "bytesFreed": int(bytes_freed), "result": result, "reversible": reversible, "undoHint": undo_hint,
        "evidence": evidence, "note": note, "user": user_name(), "host": host_name(),
    }
    line = json.dumps({k: json_ready(v) for k, v in entry.items()}, ensure_ascii=False) + "\n"
    path = os.path.join(session, "actions.jsonl")
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        size = os.fstat(fd).st_size
        # 上次寫到一半就中斷時，最後一行沒有換行：先補上，避免兩筆黏在一起
        if size and os.pread(fd, 1, size - 1) != b"\n":
            line = "\n" + line
        os.write(fd, line.encode("utf-8"))
    finally:
        os.close(fd)


def read_actions(session: str) -> tuple[list[dict], int]:
    """回傳（紀錄, 無法解析的行數）。"""
    rows, bad = [], 0
    try:
        with open(os.path.join(session, "actions.jsonl"), encoding="utf-8", errors="replace") as f:
            for line in f:
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                    if not isinstance(row, dict):
                        raise ValueError
                    rows.append(row)
                except ValueError:
                    bad += 1
    except OSError as e:
        if e.errno != errno.ENOENT:
            bad += 1
    return rows, bad
