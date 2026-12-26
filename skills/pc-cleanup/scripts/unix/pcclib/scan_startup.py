"""scan-startup：開機與登入時自動執行的程式、排程。唯讀，只列出；停用要使用者自己在系統設定操作。"""
from __future__ import annotations

import glob
import os
import plistlib
import re

from .common import IS_LINUX, env_path, now_iso, out, pad, save_json
from .ctx import Ctx
from .i18n import msg
from .mask import hide_user, protect_command

MAX_FILE = 1 << 20


def _read(ctx: Ctx, path: str) -> bytes:
    real = ctx.real(path)
    if not real or not os.path.isfile(real):
        return b""
    try:
        with open(real, "rb") as f:
            return f.read(MAX_FILE)
    except OSError:
        return b""


def parse_desktop(text: str) -> dict[str, str]:
    """只取 [Desktop Entry] 區段的鍵值。"""
    res, on = {}, False
    for line in text.split("\n"):
        line = line.strip()
        if line.startswith("["):
            on = line == "[Desktop Entry]"
        elif on and "=" in line and not line.startswith("#"):
            k, _, v = line.partition("=")
            res.setdefault(k.strip(), v.strip())
    return res


def parse_crontab(text: str) -> list[tuple[str, str]]:
    """使用者的 crontab：回傳（時間, 指令）。"""
    res = []
    for line in text.split("\n"):
        line = line.strip()
        if not line or line.startswith("#") or re.match(r"^\w+\s*=", line):
            continue
        m = re.match(r"^(@\w+|(?:\S+\s+){4}\S+)\s+(.*)$", line)
        if m:
            res.append((m.group(1), m.group(2)))
    return res


def _linux(ctx: Ctx) -> tuple[list[dict], list[dict]]:
    startup, tasks = [], []
    conf = env_path("XDG_CONFIG_HOME") or os.path.join(ctx.home, ".config")
    seen = set()
    # 使用者的同名檔案會取代系統的（Autostart 規格）
    for d in [conf, *[x for x in os.environ.get("XDG_CONFIG_DIRS", "/etc/xdg").split(":") if x.startswith("/")]]:
        for f in sorted(glob.glob(os.path.join(glob.escape(os.path.join(d, "autostart")), "*.desktop"))):
            if os.path.basename(f) in seen:
                continue
            seen.add(os.path.basename(f))
            e = parse_desktop(_read(ctx, f).decode("utf-8", "replace"))
            off = e.get("Hidden", "").lower() == "true" or e.get("X-GNOME-Autostart-enabled", "").lower() == "false"
            startup.append({"Name": e.get("Name") or os.path.basename(f), "Location": hide_user(f), "Command": protect_command(e.get("Exec", "")), "State": "disabled" if off else "enabled"})
    for base, scope in ((os.path.join(conf, "systemd/user"), "systemd --user"), ("/etc/systemd/user", "systemd --user"), ("/etc/systemd/system", "systemd")):
        for link in sorted(glob.glob(os.path.join(glob.escape(base), "*.wants", "*"))):
            unit = os.path.basename(link)
            row = {"Name": unit, "Location": f"{scope}: {os.path.basename(os.path.dirname(link))}", "Command": "", "State": "enabled"}
            if unit.endswith(".timer"):
                tasks.append({"Name": unit, "Path": row["Location"], "Author": scope, "Command": ""})
            elif unit.endswith((".service", ".socket", ".path")) and not any(s["Name"] == unit and s["Location"].startswith(scope + ":") for s in startup):
                startup.append(row)
    return startup, tasks


def _mac(ctx: Ctx) -> tuple[list[dict], list[dict]]:
    startup, tasks, disabled = [], [], {}
    for domain in (f"gui/{os.getuid()}", "system"):
        r = ctx.runner.run(["/bin/launchctl", "print-disabled", domain], timeout=15)
        for label, state in re.findall(r'"([^"]+)"\s*=>\s*(\w+)', r.out):
            disabled[label] = state in ("true", "disabled")
    for d in (os.path.join(ctx.home, "Library/LaunchAgents"), "/Library/LaunchAgents", "/Library/LaunchDaemons"):
        for f in sorted(glob.glob(os.path.join(glob.escape(d), "*.plist"))):
            try:
                p = plistlib.loads(_read(ctx, f))
                if not isinstance(p, dict):
                    raise ValueError
            except Exception:  # plistlib 對壞掉的檔案會丟出多種例外
                startup.append({"Name": os.path.basename(f), "Location": hide_user(d), "Command": "", "State": "unreadable"})
                continue
            label = str(p.get("Label") or os.path.basename(f)[:-6])
            argv = p.get("ProgramArguments")
            cmd = [str(x) for x in argv] if isinstance(argv, list) and argv else [str(p.get("Program", ""))]
            state = "disabled" if disabled.get(label, bool(p.get("Disabled"))) else "enabled" if p.get("RunAtLoad") or p.get("KeepAlive") else "on-demand"
            startup.append({"Name": label, "Location": hide_user(d), "Command": protect_command(cmd), "State": state})
            if p.get("StartInterval") or p.get("StartCalendarInterval"):
                tasks.append({"Name": label, "Path": hide_user(d), "Author": "launchd", "Command": protect_command(cmd)})
    return startup, tasks


def scan_startup(args, session: str) -> int:
    ctx = Ctx(session)
    startup, tasks = (_linux if IS_LINUX else _mac)(ctx)
    cron = ctx.runner.run(["crontab", "-l"], timeout=10)
    for when, cmd in parse_crontab(cron.out if cron.ok else ""):
        safe = protect_command(cmd)
        if when == "@reboot":
            startup.append({"Name": "crontab @reboot", "Location": "crontab", "Command": safe, "State": "enabled"})
        else:
            tasks.append({"Name": safe[:60], "Path": f"crontab: {when}", "Author": "crontab", "Command": safe})
    notes = []
    if not IS_LINUX:
        notes.append(msg("「系統設定 > 一般 > 登入項目與延伸功能」裡的登入項目，macOS 沒有不需要額外權限的查詢方式，請使用者自己打開看。",
                         "Login items in System Settings > General > Login Items & Extensions cannot be queried without extra permission; ask the user to look there."))
    save_json(session, "startup.json", {"collectedAt": now_iso(), "startup": startup, "scheduledTasks": tasks, "notes": notes})
    user = [s for s in startup if not s["Location"].startswith("systemd:")]
    out(msg(f"自動啟動項目 {len(startup)} 個，排程 {len(tasks)} 個（只列出，沒有修改）", f"{len(startup)} startup items, {len(tasks)} scheduled tasks (listed only, nothing changed)"))
    for s in user:
        out(f"  [{s['State']}] {pad(s['Name'], 40)} {s['Location']}  {s['Command']}")
    if len(user) < len(startup):
        out(msg(f"另有 {len(startup) - len(user)} 個系統層的 systemd 服務，見 startup.json。", f"Plus {len(startup) - len(user)} system-level systemd services, see startup.json."))
    for t in tasks:
        out(f"  {msg('排程', 'Task')} {pad(t['Name'], 40)} {t['Path']}")
    for n in notes:
        out(n)
    return 0
