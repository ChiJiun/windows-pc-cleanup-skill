"""永久刪除：clear-folder（清空快取資料夾）與 clean-old-files（刪除舊檔）。

刪除全程用資料夾的檔案描述元（dir_fd）與 O_NOFOLLOW：檢查過的資料夾就算被換成符號連結，也不會刪到別的地方。
連結只刪連結本身；不進入其他檔案系統。
"""
from __future__ import annotations

import errno
import fnmatch
import os
import shlex
import stat
import time
from dataclasses import dataclass, field

from . import interrupt
from .common import PccError, fmt_size, is_root, log_action, out, printable, text_safe, write_private
from .fsutil import DIR_FLAGS, MountTable, file_age_time, is_under
from .guard import CLEAR, OLD, Guard, Target
from .i18n import msg
from .procs import Usage, describe, list_procs, running
from .runcmd import Runner

EXIT_OK, EXIT_PARTIAL, EXIT_REFUSED, EXIT_RUNNING = 0, 1, 2, 3

# rename 也要支援 dir_fd（垃圾桶用）
SAFE_PLATFORM = {os.open, os.stat, os.unlink, os.rmdir, os.rename} <= os.supports_dir_fd and os.scandir in os.supports_fd \
    and os.stat in os.supports_follow_symlinks


def require_not_root() -> None:
    if is_root():
        raise PccError(msg("以 root 執行時不清理任何東西。請用一般使用者執行；需要 root 的項目請使用者自己用官方指令處理。",
                           "Nothing is cleaned when running as root. Run as a normal user; items that need root must be handled by the user with the official commands."))
    if not SAFE_PLATFORM:
        raise PccError(msg("這個平台的 Python 不支援安全刪除需要的 dir_fd，不清理。", "This Python does not support dir_fd operations needed for safe deletion; nothing is cleaned."))


@dataclass
class Sweep:
    """一次走訪的結果。試跑和實際執行用同一段程式，數字的算法完全相同。"""
    files: int = 0
    bytes: int = 0          # 會釋放（或已釋放）的實際占用；還有其他硬連結的檔案不算
    shared: int = 0         # 還有硬連結在別處、刪了也不會釋放的檔案數
    kept: int = 0           # clean-old-files：不符合條件而保留
    interrupted: bool = False
    failed: list = field(default_factory=list)   # (路徑, 原因)
    deleted: list = field(default_factory=list)  # (大小, 路徑)
    _seen: dict = field(default_factory=dict)

    def account(self, st: os.stat_result, applied: bool) -> int:
        size = st.st_blocks * 512
        self.files += 1
        if st.st_nlink > 1:
            # 實際刪除時 nlink 會隨著刪除遞減，走到最後一個連結才會是 1；試跑時自己數
            key = (st.st_dev, st.st_ino)
            self._seen[key] = self._seen.get(key, 0) + 1
            if applied or self._seen[key] < st.st_nlink:
                self.shared += 1
                return 0
            self.shared -= self._seen[key] - 1
        self.bytes += size
        return size


@dataclass
class _Frame:
    fd: int
    path: str
    names: list
    name: str = ""          # 在上層資料夾裡的名稱（最上層是空字串）
    removable: bool = False


def _reason(e: OSError) -> str:
    return e.strerror or str(e)


def sweep(target: Target, mounts: MountTable, apply: bool, cut: float | None = None, exclude: list[str] | None = None,
          record: bool = False) -> Sweep:
    """走訪 target 的內容。cut=None：全部刪除；有 cut：只刪早於 cut 的一般檔案，以及因此變空而且也是舊的資料夾。"""
    res = Sweep()

    def fail(path: str, why: str) -> None:
        res.failed.append((path, why))

    try:
        top = os.open(target.path, DIR_FLAGS)
    except OSError as e:
        raise PccError(msg(f"無法開啟 {target.path}：{_reason(e)}", f"Cannot open {target.path}: {_reason(e)}"))
    st = os.fstat(top)
    if (st.st_dev, st.st_ino) != target.ident:
        os.close(top)
        raise PccError(msg(f"檢查之後資料夾被換掉了，已停止：{target.path}", f"The folder was replaced after it was checked; stopped: {target.path}"))
    ages: dict = {}  # 硬連結：（裝置, inode）-> 第一次看到的 ctime

    def age_time(st: os.stat_result) -> float:
        # 刪掉一個硬連結會更新其他連結的 ctime；用第一次看到的，試跑和實際執行的判斷才會一致
        if st.st_nlink > 1 or (st.st_dev, st.st_ino) in ages:
            return max(st.st_mtime, ages.setdefault((st.st_dev, st.st_ino), st.st_ctime))
        return file_age_time(st)

    stack = [_Frame(top, target.path, sorted(os.listdir(top), reverse=True))]
    try:
        while stack:
            if interrupt.hit():
                res.interrupted = True
                break
            f = stack[-1]
            if not f.names:
                stack.pop()
                os.close(f.fd)
                if f.removable and apply and stack:
                    try:
                        os.rmdir(f.name, dir_fd=stack[-1].fd)
                    except OSError as e:
                        # 清舊檔時資料夾裡還有新檔案是正常的；其他情況才算失敗
                        if not (cut is not None and e.errno in (errno.ENOTEMPTY, errno.EEXIST)):
                            fail(f.path, _reason(e))
                continue
            name = f.names.pop()
            path = f.path.rstrip("/") + "/" + name
            if exclude and len(stack) == 1 and any(fnmatch.fnmatchcase(name, x) for x in exclude):
                res.kept += 1
                continue
            if mounts.is_point(path):
                fail(path, msg("掛載點", "mount point"))
                continue
            try:
                st = os.stat(name, dir_fd=f.fd, follow_symlinks=False)
                if stat.S_ISDIR(st.st_mode):
                    if st.st_dev != target.fs_dev:
                        fail(path, msg("在其他檔案系統上", "on another file system"))
                        continue
                    fd = os.open(name, DIR_FLAGS, dir_fd=f.fd)
                    now = os.fstat(fd)
                    if (now.st_dev, now.st_ino) != (st.st_dev, st.st_ino):
                        os.close(fd)
                        fail(path, msg("處理途中被換掉了", "replaced while being handled"))
                        continue
                    try:
                        names = sorted(os.listdir(fd), reverse=True)
                    except OSError:
                        os.close(fd)
                        raise
                    stack.append(_Frame(fd, path, names, name, cut is None or file_age_time(st) < cut))
                    continue
                if cut is not None and (not stat.S_ISREG(st.st_mode) or age_time(st) >= cut):
                    res.kept += 1  # 連結、socket 等不是舊檔清理的對象
                    continue
                if apply:
                    os.unlink(name, dir_fd=f.fd)
                size = res.account(st, apply)
                if record:
                    res.deleted.append((size, path))
            except FileNotFoundError:
                continue  # 別的程式剛刪掉
            except OSError as e:
                fail(path, _reason(e))
    except KeyboardInterrupt:
        # 停下來，但已經刪掉的仍要寫進紀錄
        res.interrupted = True
    finally:
        for f in stack:
            os.close(f.fd)
    if res.interrupted and not apply:  # 算到一半的數字不能當成估計，更不能接著刪除
        raise KeyboardInterrupt
    return res


def _procs(runner: Runner, names: list[str]) -> tuple[list, bool]:
    try:
        return list_procs(runner), True
    except OSError:
        if names:
            raise PccError(msg("無法取得程序清單，不能確認相關程式是否正在執行，已停止。", "The process list could not be read, so it is unknown whether the related apps are running; stopped."))
        return [], False


def busy(runner: Runner, names: list[str], path: str) -> list[str]:
    """正在使用的程式：指定的程式名稱，以及工作目錄或執行檔在這個位置裡的程序。"""
    procs, _ok = _procs(runner, names)
    found = running(procs, names)
    using = [describe(p) for p, _why in Usage(procs, runner).users_of(path, kinds=("cwd", "exe"))]
    return found + using[:10] + ([msg(f"另外 {len(using) - 10} 個", f"{len(using) - 10} more")] if len(using) > 10 else [])


def split_names(values: list[str] | None) -> list[str]:
    return [x.strip() for v in values or [] for x in v.split(",") if x.strip()]


def free_bytes(path: str) -> int | None:
    """可用空間；量不到時回傳 None（只影響備註，不能讓已經做的刪除沒有紀錄）。"""
    try:
        v = os.statvfs(path)
        return v.f_bavail * v.f_frsize
    except OSError:
        return None


def _detail_log(session: str, prefix: str, sw: Sweep) -> str:
    rows = [f"DELETED\t{size}\t{printable(p)}" for size, p in sw.deleted]
    rows += [f"SKIPPED\t0\t{printable(p)}\t{printable(why)}" for p, why in sw.failed]
    name = f"{prefix}-{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}.log"
    write_private(os.path.join(session, name), ("\n".join(rows) + "\n").encode("utf-8"))
    return name


def _dry_run_note() -> None:
    out(msg("試跑模式：沒有刪除任何檔案。確認後加上 --apply 執行。", "Dry run: nothing was deleted. Add --apply after confirming."))


def known_procs(path: str) -> list[str]:
    """清單裡有這個快取時，擁有它的程式名稱。使用者沒有指定 --process-names 也會檢查。"""
    from .cachelist import all_entries  # 避免循環匯入
    from .ctx import Ctx
    ctx = Ctx()
    res: list[str] = []
    for e in all_entries(ctx):
        real = ctx.real(e.path) if e.procs else None
        if real and (is_under(path, real) or is_under(real, path)):
            res += [p for p in e.procs if p not in res]
    return res


def _run(args, session: str, purpose: str, label: str, action: str, command: str, cut: float | None, exclude: list[str]) -> int:
    require_not_root()
    mounts = MountTable.load()
    runner = Runner(mounts)
    names = split_names(args.process_names)
    category = msg("清理", "Cleanup")
    guard = Guard(mounts, session)
    try:
        target = guard.check(args.path, purpose, args.allow_git_repos)
    except PccError as e:
        if args.apply:
            log_action(session, category, action, args.path, command, result="skipped", note=str(e))
        raise
    names += [n for n in known_procs(target.path) if n not in names]
    plan = sweep(target, mounts, False, cut, exclude)
    out(msg(f"{label}：{fmt_size(plan.bytes)}（{plan.files} 個檔案，估計值）", f"{label}: {fmt_size(plan.bytes)} ({plan.files} files, estimate)"))
    if target.path != args.path.rstrip("/"):
        out(msg(f"實際位置：{target.path}", f"Real location: {target.path}"))
    if plan.shared:
        out(msg(f"另有 {plan.shared} 個檔案在別處還有硬連結，刪除後不會釋放空間。", f"{plan.shared} more files have hard links elsewhere, so deleting them frees nothing."))
    if plan.failed:
        out(msg(f"有 {len(plan.failed)} 個項目讀不到或不處理，不在上面的數字裡。", f"{len(plan.failed)} items could not be read or are not handled; they are not counted above."))
    using = busy(runner, names, target.path)
    if using:
        text = ", ".join(using)
        out(msg(f"中止：{text} 正在執行或正在使用這個資料夾，請先關閉。", f"Aborted: {text} is running or using this folder. Close it first."))
        if args.apply:
            log_action(session, category, action, target.path, command, result="skipped", note=msg(f"程式執行中：{text}", f"App running: {text}"))
        return EXIT_RUNNING
    if interrupt.hit():
        raise KeyboardInterrupt
    if not args.apply:
        _dry_run_note()
        return EXIT_OK
    # 刪除前重新檢查一次：位置、擁有者、git 專案都要和剛才一樣
    again = guard.check(args.path, purpose, args.allow_git_repos)
    if (again.path, again.ident) != (target.path, target.ident):
        raise PccError(msg("檢查之後位置變了，已停止。", "The location changed after it was checked; stopped."))
    with interrupt.hold():  # 從第一個刪除到寫完紀錄之間，收到中斷只會停下來，不會跳過紀錄
        before = free_bytes(target.path)
        done = sweep(again, mounts, True, cut, exclude, record=purpose == OLD)
        after = free_bytes(target.path)
        evidence, extra = "", ""
        if done.failed or done.deleted:
            try:
                evidence = _detail_log(session, "clean-old-files" if purpose == OLD else "clear-folder", done)
            except OSError as e:
                extra = msg(f"；明細檔寫不進去（{_reason(e)}）", f"; the detail log could not be written ({_reason(e)})")
        note = msg(f"刪除 {done.files} 個，略過 {len(done.failed)} 個（沒有權限、被換掉或在其他檔案系統；原因見明細）",
                   f"Deleted {done.files}, skipped {len(done.failed)} (no permission, replaced or on another file system; see the detail log)") + extra
        if before is None or after is None:
            note += msg("；磁碟可用空間的變化量不到", "; the change in free space could not be measured")
        else:
            note += msg(f"；同一段時間磁碟可用空間變化 {after - before:+,} 位元組", f"; free space changed by {after - before:+,} bytes meanwhile")
        hint = msg("暫存檔，無法還原，也不需要還原", "Temporary files; cannot and need not be restored") if purpose == OLD else \
            msg("快取會由程式自動重建，不需要還原", "The app rebuilds its cache automatically; no restore needed")
        if done.interrupted:
            note = msg("執行到一半被中斷；", "Interrupted before it finished; ") + note
        try:
            log_action(session, category, action, target.path, command, done.bytes, "partial" if done.failed or done.interrupted else "done", "no", hint, evidence, note)
        except OSError as e:
            raise PccError(msg(f"已刪除 {done.files} 個檔案（{fmt_size(done.bytes)}），但紀錄寫不進去：{_reason(e)}",
                               f"Deleted {done.files} files ({fmt_size(done.bytes)}), but the log could not be written: {_reason(e)}"))
    out(msg(f"已刪除 {done.files} 個檔案，釋放 {fmt_size(done.bytes)}，略過 {len(done.failed)} 個。", f"Deleted {done.files} files, freed {fmt_size(done.bytes)}, skipped {len(done.failed)}."))
    if evidence:
        out(msg(f"明細：{os.path.join(session, evidence)}", f"Detail log: {os.path.join(session, evidence)}"))
    return EXIT_PARTIAL if done.failed or done.interrupted else EXIT_OK


def _command(name: str, args) -> str:
    extra = " --allow-git-repos" if args.allow_git_repos else ""
    return f"pc_cleanup.py {name} --path {shlex.quote(text_safe(args.path))}{extra}"


def clear_folder(args, session: str) -> int:
    """清空快取資料夾的內容，保留資料夾本身。"""
    label = args.label or args.path
    return _run(args, session, CLEAR, label, msg(f"清除快取：{label}", f"Clear cache: {label}"),
                _command("clear-folder", args) + " --apply", None, [])


def clean_old_files(args, session: str) -> int:
    """刪除超過 N 天沒有變動的檔案。"""
    days = args.older_than_days
    if days < 0:
        raise PccError(msg("--older-than-days 不能是負數", "--older-than-days must not be negative"))
    exclude = split_names(args.exclude_top_level)
    skip = f" --exclude-top-level {shlex.quote(','.join(exclude))}" if exclude else ""
    label = msg(f"{args.path} 超過 {days} 天沒有變動的檔案", f"Files in {args.path} unchanged for {days} days")
    if exclude:
        label += msg(f"（排除 {', '.join(exclude)}）", f" (excluding {', '.join(exclude)})")
    return _run(args, session, OLD, label, msg(f"刪除超過 {days} 天的舊檔", f"Delete files older than {days} days"),
                _command("clean-old-files", args) + f" --older-than-days {days}{skip} --apply", time.time() - days * 86400, exclude)
