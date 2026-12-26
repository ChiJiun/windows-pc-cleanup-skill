"""build-report：把工作階段資料夾裡的紀錄整理成一份 HTML 報告。

單一離線檔案：沒有腳本、不載入外部資源（另以 CSP 禁止）。所有值都經過 esc() 跳脫。
"""
from __future__ import annotations

import datetime as dt
import hashlib
import html
import os

from .common import fmt_size, host_name, out, printable, read_actions, read_json, write_private
from .fsutil import MountTable, disks
from .i18n import msg

CSS = """
:root{--bg:#f7f7f5;--card:#ffffff;--text:#1d1d1b;--muted:#6b6b66;--line:#e3e2dc;--accent:#2f5d8a;--ok:#2e7d4f;--warn:#a86400;--bad:#b3261e;--info:#4a5d73;--chip:#efeee9}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){--bg:#161615;--card:#1f1f1d;--text:#ecebe6;--muted:#a3a29b;--line:#34332f;--accent:#8fb6dd;--ok:#7cc79a;--warn:#e0a54a;--bad:#ef8a80;--info:#a9b8c9;--chip:#2a2a27}}
:root[data-theme="dark"]{--bg:#161615;--card:#1f1f1d;--text:#ecebe6;--muted:#a3a29b;--line:#34332f;--accent:#8fb6dd;--ok:#7cc79a;--warn:#e0a54a;--bad:#ef8a80;--info:#a9b8c9;--chip:#2a2a27}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.6 "Segoe UI","Microsoft JhengHei","Noto Sans TC",system-ui,sans-serif}
main{max-width:1100px;margin:0 auto;padding:32px 16px 64px}h1{font-size:26px;margin:0 0 4px}h2{font-size:19px;margin:40px 0 12px;padding-bottom:6px;border-bottom:1px solid var(--line)}h3{font-size:16px;margin:20px 0 8px}
.meta{color:var(--muted);font-size:13px}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin-top:16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}.card .k{color:var(--muted);font-size:13px}.card .v{font-size:22px;font-weight:600;margin-top:2px}.card .s{font-size:13px;color:var(--muted)}
.pos{color:var(--ok)}.neg{color:var(--bad)}.tbl{overflow-x:auto;background:var(--card);border:1px solid var(--line);border-radius:10px}
table{border-collapse:collapse;width:100%;font-size:13.5px}th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--line);vertical-align:top}th{color:var(--muted);font-weight:600;white-space:nowrap;background:var(--chip)}tr:last-child td{border-bottom:0}
td.num{text-align:right;white-space:nowrap;font-variant-numeric:tabular-nums}code{font-family:Consolas,"Cascadia Mono",monospace;font-size:12.5px;background:var(--chip);padding:1px 5px;border-radius:4px;word-break:break-all}
.chip{display:inline-block;padding:1px 8px;border-radius:999px;font-size:12px;background:var(--chip);white-space:nowrap}.c-critical,.c-failed{color:var(--bad)}.c-warn,.c-partial,.c-pending{color:var(--warn)}.c-info,.c-skipped{color:var(--info)}.c-done{color:var(--ok)}
.finding{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--info);border-radius:8px;padding:10px 14px;margin:8px 0}.finding.critical{border-left-color:var(--bad)}.finding.warn{border-left-color:var(--warn)}.finding .t{font-weight:600}.finding .d,.finding .a{font-size:13.5px;color:var(--muted)}
.note{font-size:13px;color:var(--muted);margin:8px 0}ol,ul{padding-left:22px}li{margin:4px 0}
@media print{body{background:#fff}.card,.tbl,.finding{break-inside:avoid}}
"""


NUM = ' class="num"'


class Raw(str):
    """已經是安全 HTML 的字串；其他值一律跳脫。"""


def esc(v) -> str:
    if v is None:
        return ""
    return v if isinstance(v, Raw) else html.escape(printable(v), quote=True)


def sz(v) -> str:
    try:
        return fmt_size(v) if v and float(v) > 0 else "—"
    except (TypeError, ValueError, OverflowError):
        return "—"


def rows_of(obj, key: str) -> list[dict]:
    """工作階段的 JSON 可能被改過或不完整：只取出是物件的項目。"""
    v = obj.get(key) if isinstance(obj, dict) else None
    return [x for x in v if isinstance(x, dict)] if isinstance(v, list) else []


def part(obj, key: str) -> dict:
    v = obj.get(key) if isinstance(obj, dict) else None
    return v if isinstance(v, dict) else {}


def code(v) -> Raw:
    return Raw(f"<code>{esc(v)}</code>")


def chip(cls: str, text) -> Raw:
    cls = cls if cls in ("done", "partial", "skipped", "failed", "pending", "critical", "warn", "info") else "info"
    return Raw(f'<span class="chip c-{cls}">{esc(text)}</span>')


def lines(*xs) -> Raw:
    return Raw("".join(f"<div>{esc(x)}</div>" for x in xs if x not in (None, "")))


def _td(c, num: bool) -> str:
    return f"<td{NUM if num else ''}>{esc(c)}</td>"


def table(heads: list[str], rows: list[list], num: tuple = ()) -> str:
    h = "".join(f"<th>{esc(x)}</th>" for x in heads)
    b = "".join("<tr>" + "".join(_td(c, i in num) for i, c in enumerate(r)) + "</tr>" for r in rows)
    return f'<div class="tbl"><table><thead><tr>{h}</tr></thead><tbody>{b}</tbody></table></div>'


def card(k, v, s="", cls: str = "") -> str:
    return f'<div class="card"><div class="k">{esc(k)}</div><div class="v{" " + cls if cls in ("pos", "neg") else ""}">{esc(v)}</div><div class="s">{esc(s)}</div></div>'


def note(text) -> str:
    return f'<p class="note">{esc(text)}</p>'


# 工作階段裡的檔案各是什麼
def file_purpose(name: str) -> str:
    known = {
        "baseline.json": msg("開始時的磁碟可用空間", "free space at the start"), "overview.json": msg("系統概況", "system overview"),
        "cleanup-targets.json": msg("快取與暫存掃描", "cache and temp scan"), "large-items.json": msg("大型檔案與資料夾掃描", "large files and folders scan"),
        "dev-artifacts.json": msg("開發產物掃描", "dev artifacts scan"), "system-items.json": msg("系統層項目掃描", "system items scan"),
        "startup.json": msg("自動啟動項目", "startup items"), "memory.json": msg("記憶體分析", "memory analysis"), "health.json": msg("健康檢查", "health check"),
        "actions.jsonl": msg("每個動作的紀錄（一行一筆 JSON）", "log of every action (one JSON per line)"),
    }
    if name in known:
        return known[name]
    if name.startswith(("clean-old-files-", "clear-folder-")) and name.endswith(".log"):
        return msg("刪除與略過的檔案明細", "list of deleted and skipped files")
    return msg("其他", "other")


def sha256(path: str) -> str:
    h = hashlib.sha256()
    try:
        with open(path, "rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                h.update(block)
        return h.hexdigest()
    except OSError:
        return "—"


def _load(session: str, name: str) -> dict | None:
    d = read_json(session, name + ".json")
    return d if isinstance(d, dict) else None


def drop_resolved(acts: list[dict]) -> list[dict]:
    """trash 搬移前先寫一筆 pending，搬完再寫結果：一筆結果只抵銷它前面最近的一筆 pending，其餘的 pending 照樣列出。

    skipped 不是搬移的結果（例如第二次執行時程式正在使用），不能把上一次中斷留下的 pending 蓋掉。
    """
    waiting: dict = {}
    drop = set()
    for i, a in enumerate(acts):
        key = tuple(str(a.get(k)) for k in ("action", "target", "command"))
        if a.get("result") == "pending":
            waiting.setdefault(key, []).append(i)
        elif a.get("result") in ("done", "partial", "failed") and waiting.get(key):
            drop.add(waiting[key].pop())
    return [a for i, a in enumerate(acts) if i not in drop]


def render(session: str, title: str, now_drives: list[dict]) -> str:
    base, ov, health, targets, large, dev, sysi, startup, mem = (_load(session, n) for n in (
        "baseline", "overview", "health", "cleanup-targets", "large-items", "dev-artifacts", "system-items", "startup", "memory"))
    acts, bad = read_actions(session)
    acts = drop_resolved(acts)
    result = {"done": msg("完成", "Done"), "partial": msg("部分完成", "Partial"), "skipped": msg("略過", "Skipped"), "failed": msg("失敗", "Failed"), "pending": msg("待決定", "Pending")}
    rev = {"yes": msg("可還原", "Reversible"), "recycle-bin": msg("垃圾桶", "Trash"), "undo-script": msg("還原腳本", "Undo script"), "reinstall": msg("重新安裝", "Reinstall"), "no": msg("不可還原", "Not reversible")}
    sev = {"critical": msg("嚴重", "Critical"), "warn": msg("注意", "Warning"), "info": msg("資訊", "Info")}
    ran = [a for a in acts if a.get("result") in ("done", "partial", "failed")]
    rest = [a for a in acts if a.get("result") not in ("done", "partial", "failed")]
    freed = sum(a["bytesFreed"] for a in ran if isinstance(a.get("bytesFreed"), int))
    o = [f'<!doctype html><html lang="{msg("zh-Hant", "en")}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
         '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'">'
         f"<title>{esc(title)}</title><style>{CSS}</style></head><body><main><h1>{esc(title)}</h1>"]
    bar = msg("｜", " | ")
    meta = [msg("產生時間 ", "Generated ") + dt.datetime.now().strftime("%Y-%m-%d %H:%M"), msg("電腦 ", "Computer ") + host_name(), msg("工作階段開始 ", "Session started ") + str((base or {}).get("createdAt", "—"))]
    o.append(f'<div class="meta">{esc(bar.join(meta))}</div>')
    if ov:
        o.append(f'<div class="meta">{esc(bar.join(str(x) for x in (ov.get("os"), ov.get("model"), ov.get("cpu"), msg("記憶體 ", "RAM ") + sz(ov.get("ramTotalBytes"))) if x))}</div>')

    # ---- 一、摘要 ----
    o.append(f'<h2>{esc(msg("一、摘要", "1. Summary"))}</h2><div class="grid">')
    start = {d.get("Drive"): d.get("FreeBytes") for d in rows_of(base, "drives")}
    for d in now_drives:
        b = start.get(d["Drive"])
        name = msg(f"{d['Drive']} 可用空間", f"{d['Drive']} free space")
        if isinstance(b, int):
            delta = d["FreeBytes"] - b
            o.append(card(name, sz(d["FreeBytes"]), f"{msg('開始時', 'At start')} {sz(b)}{bar}{'+' if delta >= 0 else '−'}{fmt_size(abs(delta))}"))
        else:
            o.append(card(name, sz(d["FreeBytes"]), msg("沒有開始時的紀錄", "No starting record")))
    o.append(card(msg("紀錄中的釋放量合計", "Total freed (recorded)"), sz(freed), msg("依刪除檔案的實際占用加總", "Sum of the allocated size of deleted files")))
    count = {r: sum(1 for a in acts if a.get("result") == r) for r in result}
    o.append(card(msg("已執行的動作", "Actions executed"), len(ran), bar.join(f"{result[r]} {count[r]}" for r in ("skipped", "pending", "failed"))))
    finds = rows_of(health, "findings")
    if health:
        o.append(card(msg("健康檢查", "Health check"), msg(f"{len(finds)} 項", f"{len(finds)} items"), bar.join(f"{sev[s]} {sum(1 for f in finds if f.get('Severity') == s)}" for s in sev)))
    o.append("</div>")
    o.append(note(msg("磁碟增減是「現在」與「工作階段開始時」的實測差值；期間其他程式的寫入、快照與硬連結會讓它和紀錄的釋放量不同。丟進垃圾桶的項目在清空前不會釋放空間。",
                      "Disk changes are measured now versus the session start; writes by other programs, snapshots and hard links make them differ from the recorded amount. Items in the Trash free no space until it is emptied.")))
    if bad:
        o.append(note(msg(f"actions.jsonl 有 {bad} 行無法解析，沒有列在下面。", f"{bad} lines of actions.jsonl could not be parsed and are not listed below.")))

    # ---- 二、清理與變更紀錄 ----
    o.append(f'<h2>{esc(msg("二、清理與變更紀錄", "2. Cleanup and change log"))}</h2>')
    if ran:
        o.append(table([msg("時間", "Time"), msg("類別", "Category"), msg("動作與對象", "Action and target"), msg("釋放", "Freed"), msg("結果", "Result"), msg("還原", "Undo"), msg("明細", "Evidence")], [[
            str(a.get("time", ""))[5:16].replace("T", " "), a.get("category"),
            lines(a.get("action"), code(a["target"]) if a.get("target") else "", Raw(esc(msg("指令：", "Command: ")) + code(a["command"])) if a.get("command") else "", a.get("note")),
            sz(a.get("bytesFreed")), chip(str(a.get("result")), result.get(str(a.get("result")), a.get("result"))),
            lines(rev.get(str(a.get("reversible")), a.get("reversible")), a.get("undoHint")), a.get("evidence")] for a in ran], (3,)))
    else:
        o.append(note(msg("這個工作階段沒有執行任何清理或變更。", "No cleanup or changes were made in this session.")))

    # ---- 三、略過與待決定 ----
    o.append(f'<h2>{esc(msg("三、略過與待決定的項目", "3. Skipped and pending items"))}</h2>')
    if rest:
        o.append(table([msg("狀態", "Status"), msg("類別", "Category"), msg("項目", "Item"), msg("原因與建議", "Reason and advice")], [[
            chip(str(a.get("result")), result.get(str(a.get("result")), a.get("result"))), a.get("category"), lines(a.get("action"), code(a["target"]) if a.get("target") else ""), a.get("note")] for a in rest]))
    else:
        o.append(note(msg("沒有略過或待決定的項目。", "No skipped or pending items.")))

    # ---- 四、健康檢查與記憶體 ----
    o.append(f'<h2>{esc(msg("四、軟硬體健康檢查", "4. Hardware and software health"))}</h2>')
    if health:
        o.append(note(msg(f"檢查時間 {health.get('collectedAt')}，已開機 {health.get('uptimeHours')} 小時", f"Checked at {health.get('collectedAt')}, up {health.get('uptimeHours')} hours")))
        for f in finds:
            s = f.get("Severity") if f.get("Severity") in sev else "info"
            o.append(f'<div class="finding {s}"><div class="t">{chip(s, sev[s])} {esc(f.get("Area"))}{bar}{esc(f.get("Title"))}</div>'
                     + "".join(f"<div>{esc(f.get(k))}</div>" for k in ("Detail", "Advice") if f.get(k)) + "</div>")
        if not finds:
            o.append(note(msg("沒有發現異常。", "No problems found.")))
        cpu, m, b = part(health, "cpu"), part(health, "memory"), part(health, "battery")
        o.append('<div class="grid">')
        o.append(card(msg("CPU（取樣平均）", "CPU (sampled average)"), f"{cpu.get('totalPercent')}%", msg(f"核心 {cpu.get('privilegedPercent')}%", f"kernel {cpu.get('privilegedPercent')}%")))
        o.append(card(msg("記憶體已用", "Memory used"), f"{m.get('usedPercent')}%", msg("交換空間 ", "swap ") + sz(m.get("swapUsedBytes"))))
        if b:
            o.append(card(msg("電池健康度", "Battery health"), f"{b.get('healthPercent')}%", msg("循環次數 ", "cycles ") + str(b.get("cycleCount") or "—")))
        for d in rows_of(health, "disks"):
            o.append(card(d.get("Name"), d.get("Health"), d.get("Status")))
        o.append("</div>")
        st = rows_of(health, "performanceSettings")
        if st:
            o.append(table([msg("項目", "Item"), msg("目前", "Current"), msg("說明", "Notes")], [[s.get("Name"), s.get("Value"), s.get("Advice")] for s in st]))
    else:
        o.append(note(msg("這個工作階段沒有執行 health-check。", "health-check was not run in this session.")))
    if mem:
        o.append(f'<h3>{esc(msg("記憶體分析（只讀取，沒有結束任何程序）", "Memory analysis (read-only, no process was ended)"))}</h3>')
        for f in rows_of(mem, "findings"):
            s = f.get("Severity") if f.get("Severity") in sev else "info"
            o.append(f'<div class="finding {s}"><div class="t">{chip(s, sev[s])} {esc(f.get("Title"))}</div>' + "".join(f"<div>{esc(f.get(k))}</div>" for k in ("Who", "Why", "Advice", "Caution") if f.get(k)) + "</div>")
        o.append(table([msg("程式", "App"), msg("程序數", "Processes"), msg("記憶體", "Memory"), msg("主要組成", "Mostly")], [[
            a.get("Label"), a.get("Processes"), sz(a.get("PrivateBytes")), ", ".join(f"{x.get('Name')} x{x.get('Count')}" for x in rows_of(a, "Breakdown")[:4])] for a in rows_of(mem, "apps")[:15]], (1, 2)))
        orphans = rows_of(mem, "orphans")
        if orphans:
            o.append(table([msg("可能殘留的程序", "Possibly left over"), "PID", msg("啟動時間", "Started"), msg("記憶體", "Memory"), msg("命令列（已遮蔽）", "Command line (masked)")], [[
                x.get("Name"), x.get("Pid"), x.get("Start"), sz(x.get("SubtreePrivateBytes")), code(x.get("Command"))] for x in orphans], (3,)))

    # ---- 五、掃描摘要 ----
    o.append(f'<h2>{esc(msg("五、掃描摘要", "5. Scan summary"))}</h2>')
    o.append(note(msg("風險：A＝快取，會自動重建；B＝需要使用者判斷；C＝系統層，只能由使用者用官方方式處理。大小是掃描當時的估計。", "Risk: A = cache, rebuilt automatically; B = needs your judgment; C = system level, handled only by you with official methods. Sizes are estimates from the time of the scan.")))
    t_rows = rows_of(targets, "targets")
    if t_rows:
        o.append(f'<h3>{esc(msg("快取與暫存", "Caches and temp"))}</h3>')
        o.append(table([msg("項目", "Item"), msg("風險", "Risk"), msg("大小", "Size"), msg("位置", "Location"), msg("做法", "Method")], [[
            t.get("Name"), t.get("Risk"), sz(t.get("Bytes")), code(t.get("Path")), t.get("Method")] for t in t_rows[:40]], (2,)))
        rb = part(targets, "recycleBin")
        o.append(note(msg(f"垃圾桶：{rb.get('Count')} 個項目，{sz(rb.get('Bytes'))}", f"Trash: {rb.get('Count')} items, {sz(rb.get('Bytes'))}")))
    d_rows = rows_of(dev, "items")
    if d_rows:
        o.append(f'<h3>{esc(msg("開發產物與 AI 工具暫存", "Dev artifacts and AI tool temp"))}</h3>')
        o.append(table([msg("項目", "Item"), msg("風險", "Risk"), msg("大小", "Size"), msg("最後寫入", "Last write"), msg("位置", "Location"), msg("注意", "Notes")], [[
            d.get("Name"), d.get("Risk"), sz(d.get("Bytes")), d.get("LastWrite"), code(d.get("Path")),
            lines(chip("warn", msg("使用中", "In use")) if d.get("InUse") else "", d.get("Method"), *(d["CheckBefore"] if isinstance(d.get("CheckBefore"), list) else []))] for d in d_rows[:40]], (2,)))
    for key, head in (("rootFolders", msg("最大的資料夾（上下層會重複計算）", "Largest folders (parents include children)")), ("largeFiles", msg("最大的檔案", "Largest files"))):
        rows = rows_of(large, key)
        if rows:
            o.append(f"<h3>{esc(head)}</h3>")
            o.append(table([msg("大小", "Size"), msg("位置", "Location")], [[sz(r.get("Bytes")), code(r.get("Path"))] for r in rows[:25]], (0,)))
    s_rows = rows_of(sysi, "items")
    if s_rows:
        o.append(f'<h3>{esc(msg("系統層項目（C 類，只列出）", "System items (level C, listed only)"))}</h3>')
        o.append(table([msg("項目", "Item"), msg("大小", "Size"), msg("位置", "Location"), msg("官方做法與注意事項", "Official method and notes")], [[
            s.get("Name"), sz(s.get("Bytes")) if s.get("Status") == "ok" else lines(sz(s.get("Bytes")), msg("下限或沒有權限", "lower bound or no permission")), code(s.get("Path")), lines(s.get("Method"), s.get("Note"), s.get("AdminSteps"))] for s in s_rows], (1,)))
    st_rows = [s for s in rows_of(startup, "startup") if not str(s.get("Location")).startswith("systemd:")]
    if st_rows:
        o.append(f'<h3>{esc(msg("自動啟動項目", "Startup items"))}</h3>')
        o.append(table([msg("名稱", "Name"), msg("狀態", "State"), msg("來源", "Source"), msg("指令（已遮蔽）", "Command (masked)")], [[s.get("Name"), s.get("State"), s.get("Location"), code(s.get("Command"))] for s in st_rows[:60]]))
    if not (t_rows or d_rows or rows_of(large, "rootTotals") or s_rows or st_rows):
        o.append(note(msg("這個工作階段沒有掃描結果。", "This session has no scan results.")))

    # ---- 六、溯源 ----
    o.append(f'<h2>{esc(msg("六、溯源與還原", "6. Records and undo"))}</h2>')
    o.append(note(msg("所有紀錄都在這個資料夾：", "All records are in this folder: ") + session))
    files = [n for n in sorted(os.listdir(session)) if os.path.isfile(os.path.join(session, n)) and not n.endswith((".html", ".tmp"))]
    o.append(table([msg("檔案", "File"), msg("用途", "Purpose"), msg("大小", "Size"), "SHA256"], [[n, file_purpose(n), fmt_size(os.path.getsize(os.path.join(session, n))), code(sha256(os.path.join(session, n)))] for n in files], (2,)))
    o.append(note(msg("分享報告前請先檢查：裡面有資料夾路徑、程式名稱與電腦名稱。", "Check the report before sharing it: it contains folder paths, program names and the computer name.")))
    o.append("</main></body></html>")
    return "\n".join(o)


def build_report(args, session: str) -> int:
    title = args.title or msg("電腦清理與健康檢查報告", "PC Cleanup and Health Report")
    path = os.path.join(session, "report.html")
    write_private(path, render(session, title, disks(MountTable.load())).encode("utf-8"))
    out(msg(f"報告：{path}", f"Report: {path}"))
    return 0
