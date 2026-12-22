"""Ledger of what has been published (by file hash), so a photo is never posted twice."""
import json
import os
import tempfile
from datetime import datetime, timezone
from pathlib import Path


class LedgerError(Exception):
    """The ledger exists but cannot be trusted; publishing on would risk posting a photo twice."""


class Ledger:
    def __init__(self, path: Path):
        self.path = path
        self.data: dict = {"published": {}}
        try:
            if path.stat().st_size > 5_000_000:
                raise LedgerError(f"publish ledger is too large: {path}")
            loaded = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError as e:
            if path.is_symlink():   # points to a drive that is not mounted, not a first run
                raise LedgerError(f"cannot read the publish ledger {path}: dangling link") from e
            return
        except (OSError, ValueError) as e:
            raise LedgerError(f"cannot read the publish ledger {path}: {type(e).__name__}") from e
        if not isinstance(loaded, dict) or not isinstance(loaded.get("published"), dict):
            raise LedgerError(f"publish ledger has an unexpected format: {path}")
        self.data = loaded

    def has(self, digest: str) -> bool:
        return digest in self.data["published"]

    def add(self, digest: str, media_id: str, name: str) -> None:
        self.data = Ledger(self.path).data   # keep rows the app added meanwhile
        self.data["published"][digest] = {
            "media_id": media_id, "file": name,
            "at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        }
        self._save()

    def check_writable(self) -> None:
        """Call before publishing: a post that cannot be recorded would be posted again next time."""
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryFile(dir=self.path.parent) as f:
                f.write(b"x")
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    def _save(self) -> None:
        try:
            self._write()
        except OSError as e:
            raise LedgerError(f"cannot write the publish ledger {self.path}: {type(e).__name__}") from e

    def _write(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=self.path.parent, prefix=".ledger-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self.data, f, ensure_ascii=False, indent=1)
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
