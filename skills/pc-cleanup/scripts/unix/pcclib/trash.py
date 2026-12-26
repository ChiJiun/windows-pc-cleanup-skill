"""把檔案或資料夾移到垃圾桶。

Linux：FreeDesktop Trash 規格 1.0 的家目錄垃圾桶（$XDG_DATA_HOME/Trash），會寫 .trashinfo，檔案管理員可以還原。
macOS：直接移到 ~/.Trash。不透過 Finder（會跳出自動化權限視窗）；代價是 Finder 沒有「放回原處」，
      所以原始位置寫進 actions.jsonl 與還原指令。
項目和垃圾桶不在同一個檔案系統時拒絕，不會改成複製或永久刪除。
"""
from __future__ import annotations

import datetime as dt
import errno
import os
import secrets
import shlex
from urllib.parse import quote_from_bytes

from . import interrupt
from .common import IS_MAC, PccError, env_path, fmt_size, home_dir, log_action, out, text_safe
from .delete import EXIT_OK, EXIT_PARTIAL, EXIT_RUNNING, busy, known_procs, require_not_root, split_names
from .fsutil import DIR_FLAGS, MountTable, ResolveError, measure, resolve_local
from .guard import TRASH, Guard, Target
from .i18n import msg
from .runcmd import Runner


class TrashError(Exception):
    """這個項目不能移到垃圾桶；原檔保留。"""


class Stranded(TrashError):
    """項目已經離開原位，而且沒有放回去。"""


def trash_dir() -> str:
    if IS_MAC:
        return os.path.join(home_dir(), ".Trash")
    return os.path.join(env_path("XDG_DATA_HOME") or os.path.join(home_dir(), ".local", "share"), "Trash")


def _open_own_dir(path: str, create: bool, mounts: MountTable) -> int:
    """開啟（需要時建立）垃圾桶資料夾。必須是目前使用者擁有的真實資料夾，不接受符號連結。"""
    try:
        parent = resolve_local(os.path.dirname(path), mounts)
        if not mounts.find(parent).local:
            raise ResolveError("not-local", parent)
    except ResolveError as e:
        raise TrashError(msg(f"垃圾桶的位置不能用：{e.path}", f"The Trash location cannot be used: {e.path}"))
    path = os.path.join(parent, os.path.basename(path))
    if create:
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
    fd = os.open(path, DIR_FLAGS)
    st = os.fstat(fd)
    if st.st_uid != os.geteuid():
        os.close(fd)
        raise TrashError(msg(f"垃圾桶不屬於目前使用者：{path}", f"The Trash is not owned by the current user: {path}"))
    return fd


def _absent(name: str, fd: int) -> bool:
    try:
        os.stat(name, dir_fd=fd, follow_symlinks=False)
        return False
    except FileNotFoundError:
        return True


def _candidates(name: str):
    """垃圾桶裡的檔名：先用原名，重複時加上亂數。檔名連同 .trashinfo 不能超過 255 個位元組。"""
    raw = os.fsencode(name)
    if len(raw) <= 240:
        yield name
    stem = raw[:200].decode("utf-8", "ignore") or "item"
    for _ in range(50):
        yield f"{stem}.{secrets.token_hex(4)}"


def _move(target: Target, dst_fd: int, dst_name: str) -> None:
    """在同一個檔案系統內改名。來源用上層資料夾的描述元操作，搬之前與之後都核對是檢查過的那個項目。"""
    name = os.path.basename(target.path)
    src = os.open(os.path.dirname(target.path), DIR_FLAGS)
    try:
        st = os.stat(name, dir_fd=src, follow_symlinks=False)
        if (st.st_dev, st.st_ino) != target.ident:
            raise TrashError(msg("檢查之後項目被換掉了，沒有移動", "The item was replaced after it was checked; not moved"))
        os.rename(name, dst_name, src_dir_fd=src, dst_dir_fd=dst_fd)
        now = os.stat(dst_name, dir_fd=dst_fd, follow_symlinks=False)
        if (now.st_dev, now.st_ino) != target.ident:
            if not _absent(name, src):
                raise Stranded(msg(f"移動途中項目被換掉了，原位置又出現同名的項目，所以沒有放回；搬走的那個在垃圾桶裡，名稱是 {dst_name}",
                                   f"The item was replaced while being moved, and another item now has its name, so it was not put back; what was moved is in the Trash as {dst_name}"))
            os.rename(dst_name, name, src_dir_fd=dst_fd, dst_dir_fd=src)
            raise TrashError(msg("移動途中項目被換掉了，已把搬走的那個放回原位", "The item was replaced while being moved; what was moved has been put back"))
    except OSError as e:
        if e.errno == errno.EXDEV:
            raise TrashError(_cross_device())
        raise
    finally:
        os.close(src)


def _cross_device() -> str:
    return msg("和垃圾桶不在同一個檔案系統；為了避免變成永久刪除，沒有處理。請在檔案管理員裡刪除，或先搬到家目錄所在的磁碟",
               "not on the same file system as the Trash; nothing was done, to avoid a permanent deletion. Delete it in the file manager, or move it to the home disk first")


def _trash_linux(target: Target, mounts: MountTable, before) -> str:
    base = trash_dir()
    try:
        os.makedirs(os.path.dirname(base), 0o700, exist_ok=True)
    except OSError as e:
        raise TrashError(msg(f"無法建立垃圾桶：{e.strerror}", f"Could not create the Trash: {e.strerror}"))
    fds = []
    try:
        for p in (base, os.path.join(base, "files"), os.path.join(base, "info")):
            fds.append(_open_own_dir(p, True, mounts))
        _, files, info = fds
        if os.fstat(files).st_dev != target.fs_dev:
            raise TrashError(_cross_device())
        # 規格：Path 是檔案系統的原始位元組，照 URL 的方式跳脫；家目錄垃圾桶用絕對路徑；時間是當地時間
        body = ("[Trash Info]\nPath=" + quote_from_bytes(os.fsencode(target.path), safe="/") + "\nDeletionDate="
                + dt.datetime.now().strftime("%Y-%m-%dT%H:%M:%S") + "\n").encode("ascii")
        for name in _candidates(os.path.basename(target.path)):
            try:
                # 先用 O_EXCL 建立 .trashinfo 佔住名稱，再搬檔案（規格要求的順序）
                fd = os.open(name + ".trashinfo", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=info)
            except FileExistsError:
                continue
            try:
                with os.fdopen(fd, "wb") as f:
                    f.write(body)
                if not _absent(name, files):  # 沒有 .trashinfo 的殘留項目：rename 會蓋掉它，換一個名稱
                    os.unlink(name + ".trashinfo", dir_fd=info)
                    continue
            except BaseException:
                os.unlink(name + ".trashinfo", dir_fd=info)
                raise
            try:
                before(os.path.join(base, "files", name))
                _move(target, files, name)
                return os.path.join(base, "files", name)
            finally:
                if _absent(name, files):  # 沒有搬成功：收掉這次剛建立的 .trashinfo
                    os.unlink(name + ".trashinfo", dir_fd=info)
        raise TrashError(msg("垃圾桶裡找不到可用的名稱", "No free name in the Trash"))
    finally:
        for fd in fds:
            os.close(fd)


def _trash_mac(target: Target, mounts: MountTable, before) -> str:
    base = trash_dir()
    try:
        fd = _open_own_dir(base, True, mounts)
    except PermissionError:
        raise TrashError(msg("沒有權限使用 ~/.Trash。請在「系統設定 > 隱私權與安全性 > 完整磁碟取用權限」允許目前的終端機，或在 Finder 裡刪除",
                             "No permission to use ~/.Trash. Allow this terminal in System Settings > Privacy & Security > Full Disk Access, or delete the item in Finder"))
    try:
        if os.fstat(fd).st_dev != target.fs_dev:
            raise TrashError(_cross_device())
        for name in _candidates(os.path.basename(target.path)):
            if _absent(name, fd):
                before(os.path.join(base, name))
                _move(target, fd, name)
                return os.path.join(base, name)
        raise TrashError(msg("垃圾桶裡找不到可用的名稱", "No free name in the Trash"))
    finally:
        os.close(fd)


def move_to_trash(target: Target, mounts: MountTable, before=lambda where: None) -> str:
    """回傳在垃圾桶裡的位置。失敗時丟出 TrashError，原檔保留。before(位置) 在搬移前一刻呼叫，丟出例外就不搬。"""
    try:
        return (_trash_mac if IS_MAC else _trash_linux)(target, mounts, before)
    except OSError as e:
        raise TrashError(msg(f"無法移到垃圾桶：{e.strerror}", f"Could not move to the Trash: {e.strerror}"))


def _undo_hint(original: str, trashed: str) -> str:
    cmd = f"mv -n {shlex.quote(text_safe(trashed))} {shlex.quote(text_safe(original))}"
    if IS_MAC:
        return msg(f"Finder 的「放回原處」不能用在這個項目；還原：{cmd}", f"Finder's Put Back does not work for this item; to restore: {cmd}")
    return msg(f"在檔案管理員的垃圾桶按「還原」，或執行：{cmd}", f"Use Restore in the file manager's Trash, or run: {cmd}")


def trash(args, session: str) -> int:
    require_not_root()
    mounts = MountTable.load()
    runner, guard = Runner(mounts), Guard(mounts, session)
    names = split_names(args.process_names)
    category = msg("清理", "Cleanup")
    code = EXIT_OK
    for raw in args.path:
        if interrupt.hit():  # 上一項不論成功、失敗或略過，收到中斷就不再開始下一項
            raise KeyboardInterrupt
        action = msg("移到垃圾桶", "Move to Trash")
        command = f"pc_cleanup.py trash --path {shlex.quote(text_safe(raw))} --apply"

        def record(result: str, target: str, **kw) -> None:
            if args.apply:
                log_action(session, category, action, target, command, result=result, **kw)

        try:
            target = guard.check(raw, TRASH, args.allow_git_repos)
        except PccError as e:
            out(str(e))
            record("skipped", raw, note=str(e))
            code = 2
            continue
        tally, stats = measure(target.path, mounts)
        size = fmt_size(tally.bytes)
        out(msg(f"{target.path}：{size}（{tally.files} 個檔案，估計值）", f"{target.path}: {size} ({tally.files} files, estimate)"))
        if stats.errors:
            out(msg(f"有 {stats.errors} 個項目讀不到，不在數字裡。", f"{stats.errors} items could not be read and are not counted."))
        for n in target.notes:
            out(msg("注意：", "Note: ") + n)
        using = busy(runner, names + [n for n in known_procs(target.path) if n not in names], target.path)
        if using:
            text = ", ".join(using)
            out(msg(f"略過：{text} 正在執行或正在使用這個項目，請先關閉。", f"Skipped: {text} is running or using this item. Close it first."))
            record("skipped", target.path, note=msg(f"程式執行中：{text}", f"App running: {text}"))
            code = max(code, EXIT_RUNNING)
            continue
        if not args.apply:
            continue
        def pending(where: str) -> None:
            # 先記下原位置與垃圾桶裡的名稱：搬完、寫結果之前如果被強制結束或斷電，還查得到從哪裡搬到哪裡
            record("pending", target.path, reversible="recycle-bin", undo_hint=_undo_hint(target.path, where),
                   note=msg(f"開始移動。如果後面沒有這個項目的結果，代表中途被中斷：請看它在原位置，還是在 {where}",
                            f"Move started. If no result follows for this item, it was interrupted: check the original location and {where}"))
            if interrupt.hit():
                raise TrashError(msg("收到中斷，沒有移動", "Interrupted; not moved"))

        def kept(e: Exception) -> None:
            out(msg(f"沒有移動，原檔保留：{e}", f"Not moved, the original is kept: {e}"))
            record("failed", target.path, note=str(e))

        try:  # 可能要檢查很久，所以不放在 hold 裡：收到中斷要立刻停
            again = guard.check(raw, TRASH, args.allow_git_repos)
            if (again.path, again.ident) != (target.path, target.ident):
                raise TrashError(msg("檢查之後位置變了，沒有移動", "The location changed after it was checked; not moved"))
        except (TrashError, PccError) as e:
            kept(e)
            code = max(code, EXIT_PARTIAL)
            continue
        with interrupt.hold():
            try:
                where = move_to_trash(again, mounts, pending)
            except Stranded as e:
                out(str(e))
                record("partial", target.path, reversible="recycle-bin", note=str(e))
                code = max(code, EXIT_PARTIAL)
                continue
            except (TrashError, PccError) as e:
                kept(e)
                code = max(code, EXIT_PARTIAL)
                continue
            # 垃圾桶和原本在同一個磁碟，清空前不會釋放空間，所以 bytesFreed 是 0
            record("done", target.path, reversible="recycle-bin", undo_hint=_undo_hint(target.path, where),
                   note=msg(f"大小 {size}，清空垃圾桶後才會釋放空間。垃圾桶裡的位置：{where}", f"Size {size}; space is freed only after the Trash is emptied. Location in the Trash: {where}"))
        out(msg(f"已移到垃圾桶：{where}（清空垃圾桶後才會釋放 {size}）", f"Moved to the Trash: {where} ({size} is freed only after the Trash is emptied)"))
    if interrupt.hit():
        raise KeyboardInterrupt
    if not args.apply:
        out(msg("試跑模式：沒有移動任何檔案。確認後加上 --apply 執行。", "Dry run: nothing was moved. Add --apply after confirming."))
    return code
