"""Ledger of what has been published (by file hash), so a photo is never posted twice."""
import contextlib
import fcntl
import json
import os
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path


class LedgerError(Exception):
    """The ledger exists but cannot be trusted; publishing on would risk posting a photo twice."""


def is_dangling(path: Path) -> bool:
    """The path or a folder above it is a link to something that is gone (a moved folder, an unmounted drive)."""
    return any(p.is_symlink() and not p.exists() for p in (path, *path.parents))


def _sync(fd: int) -> None:
    """macOS: fsync alone may leave the data in the drive's own cache; not every disk supports F_FULLFSYNC. Same in Ledger.swift."""
    try:
        fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
    except (AttributeError, OSError):
        os.fsync(fd)


def write_synced(target: Path, content: bytes, place=os.replace) -> bool:
    """Replaces the file so that a power cut leaves either the old or the new one, and raises if it could not.
    False: the file is in place, but this disk could not confirm its new name. Same in Ledger.swift."""
    fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=".ledger-")   # O_EXCL, mode 0600
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(content)
            f.flush()
            _sync(f.fileno())
        place(tmp, target)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    # The record is in place by now, so a disk that cannot sync folders must not make this look like a failure.
    try:
        folder = os.open(target.parent, os.O_RDONLY)
        try:
            _sync(folder)
        finally:
            os.close(folder)
    except OSError:
        return False
    return True


class Ledger:
    def __init__(self, path: Path):
        self.path = path
        self.data: dict = {"published": {}}
        try:
            if path.stat().st_size > 5_000_000:
                raise LedgerError(f"publish ledger is too large: {path}")
            loaded = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError as e:
            if is_dangling(path):   # not a first run
                raise LedgerError(f"cannot read the publish ledger {path}: dangling link") from e
            return
        except (OSError, ValueError) as e:
            raise LedgerError(f"cannot read the publish ledger {path}: {type(e).__name__}") from e
        if not isinstance(loaded, dict) or not isinstance(loaded.get("published"), dict):
            raise LedgerError(f"publish ledger has an unexpected format: {path}")
        self.data = loaded

    def has(self, digest: str) -> bool:
        return digest in self.data["published"]

    def add(self, digests: list[str], media_id: str, name: str) -> None:
        """Records every photo of one post in a single write, so a carousel is never half recorded."""
        row = {"media_id": media_id, "file": name, "at": datetime.now(timezone.utc).isoformat(timespec="seconds")}
        try:
            with self._locked(wait=60) as target:   # the post is out: giving up early would lose its record
                self.data = Ledger(self.path).data   # keep rows the app added meanwhile
                self.data["published"].update({d: row for d in digests})
                self._write(target)
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    def media_ids(self, digests: list[str]) -> dict:
        rows = self.data["published"]
        return {d: rows[d].get("media_id") if isinstance(rows[d], dict) else None for d in digests if d in rows}

    def claim(self, digests: list[str], container: str, name: str, expected: dict) -> dict:
        """Call right before the publish request: records the post as unconfirmed, so a crash or a lost answer cannot
        lead to a second post. Refuses when another program recorded a photo since `expected` (media_ids when the run
        began). Returns the rows it replaced, for unclaim. Same in Ledger.swift."""
        row = {"media_id": f"unconfirmed:{container}", "file": name,
               "at": datetime.now(timezone.utc).isoformat(timespec="seconds")}
        try:
            with self._locked() as target:
                self.data = Ledger(self.path).data
                if self.media_ids(digests) != expected:
                    raise LedgerError(f"{name}: another program has just published it, or is doing so; nothing was sent")
                rows = self.data["published"]
                old = {d: rows[d] for d in digests if d in rows}
                rows.update({d: row for d in digests})
                self._write(target)
                return old
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    def unclaim(self, digests: list[str], container: str, old: dict) -> None:
        """Instagram said no: puts the rows from before claim back, except where another program recorded something since."""
        try:
            with self._locked() as target:
                self.data = Ledger(self.path).data
                rows = self.data["published"]
                for d in [d for d, m in self.media_ids(digests).items() if m == f"unconfirmed:{container}"]:
                    del rows[d]
                    if d in old:
                        rows[d] = old[d]
                self._write(target)
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    def check_writable(self) -> None:
        """Call before publishing: a post that cannot be recorded would be posted again next time."""
        try:
            with self._locked() as target, tempfile.TemporaryFile(dir=target.parent) as f:
                f.write(b"x")
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    @contextlib.contextmanager
    def _locked(self, wait: float = 2):
        """No app instance or other CLI writes meanwhile. Yields the real file, so a linked ledger stays a link.

        The lock is a file next to it (same name in Ledger.swift): the ledger itself is replaced on every write.
        """
        if is_dangling(self.path.parent):   # mkdir below would bring the missing folder back, empty
            raise FileNotFoundError(self.path.parent)
        target = Path(os.path.realpath(self.path))
        target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd = os.open(f"{target}.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            deadline = time.monotonic() + wait
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() > deadline:
                        raise
                    time.sleep(0.02)
            yield target
        finally:
            os.close(fd)   # also releases the lock

    def _write(self, target: Path) -> None:
        write_synced(target, json.dumps(self.data, ensure_ascii=False, indent=1).encode("utf-8", errors="replace"))
