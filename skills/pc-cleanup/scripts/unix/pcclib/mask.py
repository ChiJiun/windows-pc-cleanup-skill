"""遮蔽命令列裡的機密與個人資料。規則移植自 scripts/windows/scan-memory.ps1 的 Protect-PccCmd、Hide-PccUser。

這是樣式比對，不保證遮到所有機密（例如位置參數形式的密碼）。寧可多遮，也不要漏掉。
"""
from __future__ import annotations

import re
from bisect import bisect_right

from .common import home_dir, host_name, user_name

MAX_RAW = 16384   # 一個程序最多處理這麼多字：遮蔽在最壞的情況是平方時間
_I = re.IGNORECASE
# 引號沒有收尾（原本就不完整，或被截斷）時一路算到結尾
_VAL = r'''"[^"]*(?:"|\Z)|'[^']*(?:'|\Z)|[^\s"']+'''
_NOT_PASS = "".join(f"(?<!{w})" for w in ("by", "com", "sur", "tres", "band", "low", "high", "all"))
_KW1 = rf"passphrase|password|passwd|{_NOT_PASS}pass|pwd|token|secret|api[-_]?key|access[-_]?key|private[-_]?key|account[-_]?key"
_KW2 = r"auth|credential|bearer|cookie|pw|pat|otp"

# 名稱含 token／password／secret／key／auth 等字的參數。這裡不含值，下一次比對從值的開頭開始：
# 值本身又是參數名稱時（--cookie-jar --token 值），分不出哪個才是機密，兩個都遮。
_PARAM = re.compile(
    r"(?<![\w-])(?!(?:--?|/)(?:no|disable|disabled|skip|without|ignore)[-_][a-z0-9_-]*(?=\s|$))"
    r"(?!(?:auth|credentials?)[ \t]+(?-i:[a-z]+(?:-[a-z]+)*)(?=\s|$))(?!(?:pass|pw|pat)[ \t])"
    r"(?:--?|/)?\b_{0,2}(?P<name>(?:[a-z0-9]+[-_]){0,32}(?:[a-z0-9]*?(?P<kw1>" + _KW1 + r")|(?P<kw2>" + _KW2 + r"))(?P<pl>s)?"
    r"(?:[-_][a-z0-9]+){0,32})\b[\"']?\s*[=:\s]\s*(?=\S)", _I)
_VALUE = re.compile(_VAL)
_AUTH_HEADER = re.compile(r"""(\bauthorization["']?\s*[:=]\s*)(?:[a-z]+\s+)?[^\s"']+""", _I)
_BARE_TOKEN = re.compile(
    r"(?<![A-Za-z0-9_-])(?:sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}"
    r"|glpat-[A-Za-z0-9_-]{20,}|xox[abprs]-[A-Za-z0-9-]{20,}|AKIA[A-Z0-9]{16}|npm_[A-Za-z0-9]{30,}|hf_[A-Za-z0-9]{30,}"
    r"|eyJ[A-Za-z0-9_-]{5,}(?:\.[A-Za-z0-9_-]*){2,4})")  # 最後一個是 JWT：{" 開頭的 JSON 用 base64url 編碼後是 eyJ
_COOKIE_HEADER = re.compile(r"cookie[\"']?\s*:\s*$", _I)
_COUNT_NAME = re.compile(r"(^|[-_])(max|min|num|n|limit|count|budget|size|length|len|window)([-_]|$)", _I)
_TAIL_FLAG = re.compile(r"(?<![\w-])(?:-[pau]|--(?:proxy-)?user)$", _I)
_SIG = re.compile(r"(?<![A-Za-z0-9_])(sig(?:nature)?=)[^&\s\"';]+", _I)   # Azure 的 sig=、AWS 的 X-Amz-Signature= 等
_URL_CRED = re.compile(r"([a-z0-9+.-]://)[^/\s\"']+@", _I)   # 密碼裡可能有沒編碼的 @，取最後一個
_USER_PASS = (r'''(?:"(?P<u1>[^":\s]{2,}):(?!//)(?P<p1>[^"]*)(?:"|\Z)|'(?P<u2>[^':\s]{2,}):(?!//)(?P<p2>[^']*)(?:\'|\Z)'''
              r'''|(?P<u3>[^\s:"']{2,}):(?!//)(?P<p3>[^\s"']+))''')
_U_FLAG = re.compile(r"(?<![\w-])(?P<pre>(?:(?-i:-u)|--user|--proxy-user)(?:\s+|=))" + _USER_PASS, _I)
_CURL_U = re.compile(r"(?<![\w-])(?P<pre>-[0-46aBfgGiIjJklLnNOpqRsSvVZ#]{0,12}u\s*)" + _USER_PASS)
_P_FLAG = re.compile(r"(?<![\w-])(-p\s+)(" + _VAL + ")")
_PORTISH = re.compile(r'''^["']?[\d.:]{1,21}["']?$''')
_P_JOINED = re.compile(r"(?<![\w-])(-(?:hp|p))(?:" + _VAL + ")")
_CAP_P = re.compile(r"(?<![\w-])(-P\s*)(?:" + _VAL + ")")
_A_FLAG = re.compile(r"(?<![\w-])(-a\s+)(?:" + _VAL + ")")


def _prog(names: str) -> re.Pattern:
    return re.compile(r'''(?:^|[\\/"'\s])(?:''' + names + r''')(?:\.exe)?(?=["'\s]|$)''', _I)


_PROG_P = _prog(r"mysql\w*|mariadb[\w-]*|7z[a-z]{0,2}|rar|unrar|winrar")
_PROG_SSHPASS = _prog("sshpass")
_PROG_SQLCMD = _prog("sqlcmd|osql|bcp")
_PROG_REDIS = _prog("redis-cli")
_PROG_CURL = _prog("curl")
_CURL_E = re.compile(r"""(?<![\w-])(-[0-46aBfgGiIjJklLnNOpqRsSvVZ#]{0,12}E\s*|--(?:proxy-)?cert(?:\s+|=))"""   # 憑證:密碼；檔名裡的冒號寫成 \:
                     r"""(?:("(?:\\.|[^"\\:])+:)[^"]*|('(?:\\.|[^'\\:])+:)[^']*|((?:\\.|[^\s"'\\:])+:)[^\s"']+)""")
_CURL_B = re.compile(r"(?<![\w-])(-[0-46aBfgGiIjJklLnNOpqRsSvVZ#]{0,12}b\s*)(?:" + _VAL + ")")
_PROG_LDAP = _prog(r"ldap[a-z]+")
_LDAP_W = re.compile(r"(?<![\w-])(-w\s*)(?:" + _VAL + ")")
_PROG_SMB = _prog(r"smb[a-z]+|rpcclient|net|winexe")
_SMB_U = re.compile(r"""(?<![\w-])(?P<pre>-U\s*|--user(?:\s+|=))(?:"(?P<d>[^"%]+)%[^"]*|'(?P<s>[^'%]+)%[^']*|(?P<u>[^\s"'%]+)%[^\s"']+)""")
_PROG_OPENSSL = _prog("openssl")
_OPENSSL_K = re.compile(r"(?<![\w-])(-(?:[kK]|pass|passin|passout)\s+)(?:" + _VAL + ")")
_PROG_ZIP = _prog(r"zip|unzip|mosquitto_(?:pub|sub|rr)")
_ZIP_P = re.compile(r"(?<![\w-])(-[A-Za-z0-9]{0,12}P\s*)(?:" + _VAL + ")")   # 可以和其他旗標寫在一起：zip -rP 密碼
_PROG_RDP = _prog(r"[\w-]*freerdp[\w-]*")
_RDP_P = re.compile(r"""(?:(?<=")(/(?:p|gp|pth):)[^"]*|(?<=')(/(?:p|gp|pth):)[^']*|(?<!\S)(/(?:p|gp|pth):)(?:""" + _VAL + "))")


def _user_pass(m: re.Match) -> str:
    u = m.group("u1") or m.group("u2") or m.group("u3")
    p = m.group("p1") or m.group("p2") or m.group("p3") or ""
    if u.isdigit() and p.isdigit():  # uid:gid
        return m.group(0)
    q = m.group(0)[-1] if m.group(0)[-1] in "\"'" else ""
    return f"{m.group('pre')}{q}{u}:***{q}"


def mask_secrets(s: str, loose: bool = False) -> str:
    """把機密的值換成 ***。

    loose：命令列沒有保留參數邊界時使用（macOS 的 ps 把參數直接用空白接起來），值會遮到下一個 - 開頭的參數為止。
    """
    if not s:
        return s
    full = s
    s = _AUTH_HEADER.sub(r"\1***", s)
    s = _BARE_TOKEN.sub("***", s)
    flags = [m.start() for m in re.finditer(r"\s(?=-)", s)] if loose else []
    stops = set(flags)
    res, done = [], 0
    for m in _PARAM.finditer(s):
        start, name = m.end(), m.group("name")
        cookie = _COOKIE_HEADER.search(m.group(0)) if "cookie" in name.lower() else None
        if start < done and s[start] not in "\"'":
            # 值的開頭與結尾都在已經遮掉的範圍裡就跳過，否則重複的 token= 會是平方時間
            ends = "\"'\r\n" if cookie else "\"'"
            if done == len(s) or s[done] in ends or (not cookie and (done in stops if loose else s[done].isspace())):
                continue
        v = _VALUE.match(s, start)
        val, end = v.group(0), v.end()
        kw = (m.group("kw1") or m.group("kw2")).lower()
        # 數量不是機密：--tokens 5、--max-tokens=4096
        if kw == "token" and re.match(r'''^["']?\d{1,9}["']?$''', val) and (m.group("pl") or _COUNT_NAME.search(name)):
            continue
        # 編碼的第幾遍不是機密：ffmpeg -pass 1
        if name.lower() == "pass" and val in ("1", "2", "3"):
            continue
        if val[0] not in "\"'" and cookie:
            # Cookie: a=b; c=d 標頭：值裡有空白與分號，遮到引號或行尾
            stop = re.compile("[\"'\r\n]").search(s, start)
            end = stop.start() if stop else len(s)
        else:
            tail = _TAIL_FLAG.search(val, max(0, len(val) - 16))  # 值的結尾是 -p、-u 這類旗標時留著，後面的值由各自的規則處理
            if tail:
                end -= len(tail.group(0))
                if end == start:
                    continue
            elif loose and val[0] not in "\"'":
                i = bisect_right(flags, start)
                end = max(end, flags[i] if i < len(flags) else len(s))
        if start >= done:
            res.append(s[done:start])
            res.append("***")
        done = max(done, end)
    res.append(s[done:])
    s = "".join(res)
    s = _SIG.sub(r"\1***", s)
    s = _URL_CRED.sub(r"\1***@", s)
    s = _U_FLAG.sub(_user_pass, s)
    s = _P_FLAG.sub(lambda m: m.group(0) if m.group(2) == "***" or _PORTISH.match(m.group(2)) else m.group(1) + "***", s)
    if _PROG_SSHPASS.search(full):  # 純數字的密碼看起來像連接埠；這裡寧可連 ssh -p 的連接埠一起遮
        s = _P_FLAG.sub(r"\1***", s)
    if _PROG_P.search(full):
        s = _P_JOINED.sub(r"\1***", s)
    if _PROG_SQLCMD.search(full):
        s = _CAP_P.sub(r"\1***", s)
    if _PROG_REDIS.search(full):
        s = _A_FLAG.sub(r"\1***", s)
    if _PROG_CURL.search(full):
        s = _CURL_U.sub(_user_pass, s)
        s = _CURL_B.sub(r"\1***", s)
        s = _CURL_E.sub(lambda m: m.group(1) + (m.group(2) or m.group(3) or m.group(4)) + "***", s)
    if _PROG_LDAP.search(full):
        s = _LDAP_W.sub(r"\1***", s)
    if _PROG_SMB.search(full):
        s = _SMB_U.sub(lambda m: m.group("pre") + ('"' + m.group("d") if m.group("d") else "'" + m.group("s") if m.group("s") else m.group("u")) + "%***", s)
    if _PROG_OPENSSL.search(full):
        s = _OPENSSL_K.sub(r"\1***", s)
    if _PROG_ZIP.search(full):
        s = _ZIP_P.sub(r"\1***", s)
    if _PROG_RDP.search(full):
        s = _RDP_P.sub(lambda m: (m.group(1) or m.group(2) or m.group(3)) + "***", s)
    return s


# ---- 個人資料 ----

_GENERIC = {"user", "users", "admin", "administrator", "owner", "guest", "test", "root", "home", "default", "public",
            "system", "dev", "pc", "ubuntu", "runner", "localhost", "mac"}


def hide_rules(home: str, user: str, host: str) -> list[tuple[re.Pattern, str]]:
    rules = []
    if home.strip("/"):
        rules.append((re.compile(re.escape(home) + r"(?![^/\"'\s;,:)\]}])"), "~"))
    rules.append((re.compile(r"(%2F(?:Users|home)%2F)(?:(?!%2F)[^/\"'\s;,&])+", _I), r"\1<user>"))
    # 其他使用者的家目錄。/home 或 /Users 前面要是路徑開頭，避免把專案裡的 src/home/x 也換掉太多
    rules.append((re.compile(r"((?:^|[\s\"'=:,(])(?:/System/Volumes/Data)?/(?:Users|home)/)(?!Shared\b)[^/\"'\s;,:]+"), r"\1<user>"))
    # 電腦名稱常含使用者名稱（例如 alice-laptop），要先換
    names = {host, host.split(".")[0]}
    for n in sorted((x for x in names if len(x) >= 3 and x.lower() not in _GENERIC), key=len, reverse=True):
        rules.append((re.compile(r"\b" + re.escape(n) + r"\b", _I), "<computer>"))
    if len(user) >= (3 if user.isascii() else 2) and user.lower() not in _GENERIC:
        rules.append((re.compile(r"(?<![A-Za-z0-9_<])" + re.escape(user) + r"(?![A-Za-z0-9_>])", _I), "<user>"))
    return rules


_rules: list | None = None


def hide_user(s: str, rules: list | None = None) -> str:
    global _rules
    if rules is None:
        if _rules is None:
            _rules = hide_rules(home_dir(), user_name(), host_name())
        rules = _rules
    for rx, rep in rules:
        s = rx.sub(rep, s)
    return s


def squeeze(s: str, limit: int) -> str:
    s = re.sub(r"\s+", " ", s).strip()
    return s if len(s) <= limit else s[:limit] + "…"


_KV_NAME = re.compile(r"^-{0,2}_{0,2}[A-Za-z0-9_-]*$")
_KV_WORD = re.compile(_KW1 + "|" + _KW2, _I)
_KV_COUNT = re.compile(r"^-*[\w-]*(?:tokens|max|limit|count)", _I)


def join_argv(argv: list[str]) -> str:
    """把參數陣列接成一行供遮蔽。含空白的參數加引號（去掉裡面原有的引號），讓「名稱 值」的值整段都被遮掉。"""
    res, total = [], 0
    for a in argv:
        name, eq, val = a.partition("=")
        # 名稱太長的不是一般的參數名稱；不設限會在沒有意義的長字串上花很多時間
        if eq and len(name) <= 200 and _KV_NAME.match(name) and _KV_WORD.search(name) and not _KV_COUNT.match(name) and re.search(r"[\s\"']", val):
            a = name + "=***"
        elif re.search(r"[\s\"']", a):
            # 整段指令（sh -c '...'）裡的引號等一下會拿掉，要先用原本的引號判斷值的範圍
            a = '"' + re.sub(r"[\"']", "", mask_secrets(a[:MAX_RAW])) + '"'
        res.append(a[:MAX_RAW])
        total += len(res[-1])
        if total > MAX_RAW:  # 報告只顯示前 200 字
            break
    return " ".join(res)


def protect_command(cmd: list[str] | str, limit: int = 200) -> str:
    """命令列轉成可以寫進報告的文字：先遮機密與使用者名稱、電腦名稱，最後才截短。

    先截短的話，值的結尾（引號、下一個旗標）會被截掉，機密的開頭就認不出來。超過 MAX_RAW 的部分不處理也不顯示。
    """
    if not cmd:
        return ""
    if isinstance(cmd, str):
        return squeeze(hide_user(mask_secrets(squeeze(cmd, MAX_RAW), loose=True)), limit)
    return squeeze(hide_user(mask_secrets(join_argv(cmd))), limit)
