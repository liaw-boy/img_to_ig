import argparse
import contextlib
import os
import sys
from pathlib import Path

from . import __version__, files, secrets
from .config import Config, ConfigError, load
from .instagram import Client, InstagramError, UnconfirmedPost
from .net import http
from .state import Ledger, LedgerError, is_dangling, write_synced
from .storage import StorageError, TempStorage

DEFAULT_CONFIG = Path(os.environ.get("IGPUB_CONFIG", "config.toml"))
LEGACY_STATE = Path("~/.igpub/published.json").expanduser()
DEFAULT_STATE = Path(os.environ.get("IGPUB_STATE", "~/.img_to_ig/published.json")).expanduser()


def _place_new(tmp: str, new: Path) -> None:
    """Unlike a rename, never overwrites: the app may have moved the ledger and recorded a post in the meantime."""
    try:
        os.link(tmp, new)
    except FileExistsError:
        raise
    except OSError as e:
        raise LedgerError(f"could not move the old publish ledger to {new}: this disk refused a hard link "
                          f"({e.strerror}). Nothing was published; move the old file there by hand") from e
    os.unlink(tmp)


def migrate_legacy_state(old: Path, new: Path) -> None:
    """One-time move from the old ledger location; the old file goes only once the new one is safely on disk.
    A new file that appears meanwhile wins, and the old one stays. Same in Ledger.swift."""
    if new.exists() or new.is_symlink() or not old.is_file() or old.is_symlink():
        return
    with contextlib.suppress(OSError):
        new.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(new.parent, 0o700)
        if write_synced(new, old.read_bytes(), _place_new):
            old.unlink()


def _client(cfg: Config) -> Client:
    return Client(cfg, secrets.get("access_token", "IGPUB_ACCESS_TOKEN"), http)


def _storage(cfg: Config) -> TempStorage:
    return TempStorage(cfg.storage, secrets.get("s3_access_key", "IGPUB_S3_ACCESS_KEY"),
                       secrets.get("s3_secret_key", "IGPUB_S3_SECRET_KEY"), http)


def cmd_check(args, cfg: Config) -> int:
    ig = _client(cfg)
    _storage(cfg)                                   # only checks that the keys exist
    acc = ig.account()
    print(f"OK  Instagram account: @{acc.get('username', '?')} ({cfg.ig_user_id})")
    try:
        lim = ig.publishing_limit().get("data", [{}])[0]
        print(f"    publishing quota used: {lim.get('quota_usage', '?')} "
              f"of {lim.get('config', {}).get('quota_total', '?')} in the last 24 h")
    except (InstagramError, IndexError, AttributeError):
        print("    (publishing quota not available)")
    print("OK  storage keys present; the bucket itself is exercised by the first publish")
    return 0


def _plan(args, cfg: Config, ledger: Ledger):
    paths = [Path(p).expanduser() for p in args.paths]
    ok, bad = files.collect(paths, cfg.max_bytes)
    for p, why in bad:
        print(f"skip  {p.name}: {why}")
    todo, seen = [], set()
    for p in ok:
        digest = files.sha256(p)
        if digest in seen:
            print(f"skip  {p.name}: same photo as another one in this run")
            continue
        seen.add(digest)
        if ledger.has(digest) and not args.again:
            row = ledger.data["published"][digest]
            if isinstance(row, dict) and str(row.get("media_id")).startswith("unconfirmed:"):
                what = "the same photos" if row.get("file") == "carousel" else f"only {p.name}"
                print(f"skip  {p.name}: an earlier run could not be confirmed. Look at your Instagram profile; "
                      f"if it is not there, publish {what} again with --again")
            else:
                print(f"skip  {p.name}: already published")
            continue
        todo.append((p, digest))
    return todo


def _publish(ig: Client, ledger: Ledger, container: str, digests: list[str], name: str, before: dict) -> str:
    old = ledger.claim(digests, container, name, {d: before[d] for d in digests if d in before})
    try:
        media = ig.publish(container)
    except (UnconfirmedPost, KeyboardInterrupt) as e:   # it may be out: the claim stays
        what = "the same photos" if len(digests) > 1 else f"only {name}"
        note = (f"{name}: publishing could not be confirmed. Look at your Instagram profile; "
                f"if it is not there, publish {what} again with --again")
        if isinstance(e, KeyboardInterrupt):
            print(f"error: {note}", file=sys.stderr)
            raise
        raise InstagramError(f"{note}. ({e})") from None
    except InstagramError:
        with contextlib.suppress(LedgerError):   # it stays unconfirmed then, which is the safe side
            ledger.unclaim(digests, container, old)
        raise
    try:
        ledger.add(digests, media, name)
    except LedgerError as e:
        raise LedgerError(f"{name} WAS published (media id {media}) but not recorded; do not publish it again. {e}") from e
    return media


def cmd_publish(args, cfg: Config) -> int:
    if "IGPUB_STATE" not in os.environ:
        migrate_legacy_state(LEGACY_STATE, DEFAULT_STATE)
        if (LEGACY_STATE.exists() or is_dangling(LEGACY_STATE)) and not DEFAULT_STATE.exists():
            raise LedgerError(f"could not move the old publish ledger {LEGACY_STATE} to {DEFAULT_STATE}")
    ledger = Ledger(DEFAULT_STATE)
    todo = _plan(args, cfg, ledger)
    before = ledger.media_ids([d for _, d in todo])
    if args.carousel:
        if not 2 <= len(todo) <= 10:
            print(f"a carousel needs 2 to 10 photos, got {len(todo)}", file=sys.stderr)
            return 2
    else:
        todo = todo[:cfg.max_per_run]
    if not todo:
        print("nothing to publish")
        return 0

    try:
        captions = [files.caption_for(p, args.caption, cfg.default_caption) for p, _ in todo]
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    if args.dry_run:
        kind = "carousel" if args.carousel else "single posts"
        print(f"dry run: {len(todo)} photo(s) as {kind}")
        for (p, _), c in zip(todo, captions):
            print(f"  {p.name}  caption: {c[:60]!r}{'...' if len(c) > 60 else ''}")
        return 0

    ig, store = _client(cfg), _storage(cfg)
    ledger.check_writable()
    keys: list[str] = []
    try:
        if args.carousel:
            children = []
            for p, digest in todo:
                key, url = store.upload(p, digest)
                keys.append(key)
                cid = ig.create_container(url, carousel_item=True)
                ig.wait_finished(cid)
                children.append(cid)
            parent = ig.create_carousel(children, captions[0])
            ig.wait_finished(parent)
            media = _publish(ig, ledger, parent, [d for _, d in todo], "carousel", before)
            print(f"published carousel of {len(todo)}: media id {media}")
        else:
            for (p, digest), caption in zip(todo, captions):
                key, url = store.upload(p, digest)
                keys.append(key)
                cid = ig.create_container(url, caption)
                ig.wait_finished(cid)
                media = _publish(ig, ledger, cid, [digest], p.name, before)
                print(f"published {p.name}: media id {media}")
                store.delete(key)
                keys.remove(key)
    except (InstagramError, StorageError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    finally:
        for key in keys:
            store.delete(key)
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="igpub", description=__doc__ or "Publish JPEGs to Instagram.")
    ap.add_argument("--version", action="version", version=__version__)
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check", help="validate config, token and keys; show the account and quota")
    pub = sub.add_parser("publish", help="publish JPEG files / folders")
    pub.add_argument("paths", nargs="+")
    pub.add_argument("--caption", help="caption for every post (otherwise <name>.txt, then the config default)")
    pub.add_argument("--carousel", action="store_true", help="one carousel post of 2-10 photos")
    pub.add_argument("--dry-run", action="store_true", help="show what would be published, change nothing")
    pub.add_argument("--again", action="store_true", help="publish even if the same file was published before")
    args = ap.parse_args(argv)
    try:
        cfg = load(args.config.expanduser())
        return {"check": cmd_check, "publish": cmd_publish}[args.cmd](args, cfg)
    except (ConfigError, secrets.MissingSecret, InstagramError, StorageError, LedgerError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
