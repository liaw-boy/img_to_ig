import json
import contextlib
import errno
import io
import os
import stat
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

from igpub import cli, config, files, sigv4
from igpub.instagram import Client, InstagramError
from igpub.state import Ledger, LedgerError

JPEG = b"\xff\xd8\xff\xe0" + b"0" * 64


def cfg_dict(**over):
    d = {"instagram": {"user_id": "17841400000000000"},
         "storage": {"endpoint": "https://acc.r2.cloudflarestorage.com", "region": "auto", "bucket": "my-bucket"},
         "options": {}}
    for k, v in over.items():
        d[k].update(v)
    return d


class SigV4Test(unittest.TestCase):
    def test_aws_documentation_example(self):
        url = sigv4.presign("GET", "examplebucket.s3.amazonaws.com", "/test.txt",
                            access_key="AKIAIOSFODNN7EXAMPLE", secret_key="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                            region="us-east-1", expires=86400,
                            now=datetime(2013, 5, 24, tzinfo=timezone.utc))
        self.assertTrue(url.endswith("X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"))

    def test_rejects_bad_arguments(self):
        with self.assertRaises(ValueError):
            sigv4.presign("GET", "h", "no-slash", access_key="a", secret_key="b", region="r")
        with self.assertRaises(ValueError):
            sigv4.presign("GET", "h", "/x", access_key="a", secret_key="b", region="r", expires=0)


class ConfigTest(unittest.TestCase):
    def test_valid(self):
        c = config.parse(cfg_dict())
        self.assertEqual(c.api_host, "graph.instagram.com")
        self.assertEqual(c.storage.prefix, "igpub/")

    def test_rejects(self):
        bad = [cfg_dict(instagram={"user_id": "abc"}),
               cfg_dict(instagram={"api_host": "evil.example.com"}),
               cfg_dict(instagram={"api_version": "latest"}),
               cfg_dict(storage={"endpoint": "http://acc.example.com"}),
               cfg_dict(storage={"endpoint": "https://user:pw@acc.example.com"}),
               cfg_dict(storage={"prefix": "../x/"}),
               cfg_dict(storage={"bucket": "Bad Bucket"}),
               cfg_dict(options={"max_per_run": 500})]
        for d in bad:
            with self.assertRaises(config.ConfigError, msg=str(d)):
                config.parse(d)


class FilesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def test_checks(self):
        (self.tmp / "a.jpg").write_bytes(JPEG)
        (self.tmp / "b.png").write_bytes(JPEG)
        (self.tmp / "c.jpg").write_bytes(b"not a jpeg")
        (self.tmp / "d.jpg").write_bytes(JPEG + b"0" * 5000)
        (self.tmp / "e.jpg").symlink_to(self.tmp / "a.jpg")
        (self.tmp / ".hidden.jpg").write_bytes(JPEG)
        ok, bad = files.collect([self.tmp], max_bytes=2048)
        self.assertEqual([p.name for p in ok], ["a.jpg"])
        self.assertEqual({p.name for p, _ in bad}, {"c.jpg", "d.jpg", "e.jpg"})

    def test_caption_order(self):
        p = self.tmp / "a.jpg"
        p.write_bytes(JPEG)
        self.assertEqual(files.caption_for(p, None, "default"), "default")
        p.with_suffix(".txt").write_text("side", encoding="utf-8")
        self.assertEqual(files.caption_for(p, None, "default"), "side")
        self.assertEqual(files.caption_for(p, "cli", "default"), "cli")
        with self.assertRaises(ValueError):
            files.caption_for(p, "x" * 2201, "")


class LedgerTest(unittest.TestCase):
    def test_roundtrip_and_permissions(self):
        path = Path(tempfile.mkdtemp()) / "sub" / "p.json"
        led = Ledger(path)
        self.assertFalse(led.has("abc"))
        led.add(["abc"], "123", "a.jpg")
        self.assertTrue(Ledger(path).has("abc"))
        self.assertEqual(oct(path.stat().st_mode & 0o777), "0o600")

    def test_unreadable_ledger_stops_instead_of_forgetting(self):
        path = Path(tempfile.mkdtemp()) / "p.json"
        for bad in ("{not json", "[]", '{"published": []}'):
            path.write_text(bad)
            with self.assertRaises(LedgerError):
                Ledger(path)
            self.assertEqual(path.read_text(), bad)


    def test_folder_moved_away_while_publishing_is_not_recreated(self):
        with tempfile.TemporaryDirectory() as d:
            real, link = Path(d) / "real", Path(d) / "link"
            real.mkdir()
            link.symlink_to(real)
            Ledger(link / "p.json").add(["old"], "1", "a.jpg")
            led = Ledger(link / "p.json")
            real.rename(Path(d) / "moved")
            with self.assertRaises(LedgerError):
                led.add(["new"], "2", "b.jpg")
            self.assertFalse(real.exists())

    def test_file_is_synced_before_it_replaces_the_record_and_the_folder_after(self):
        with tempfile.TemporaryDirectory() as d:
            path, seen = Path(d) / "p.json", []

            def sync(fd):
                seen.append(("folder" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file", path.exists()))
            with mock.patch("igpub.state._sync", sync):
                Ledger(path).add(["abc"], "1", "a.jpg")
            self.assertEqual(seen, [("file", False), ("folder", True)])

    def test_failed_sync_keeps_the_old_record(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "p.json"
            Ledger(path).add(["old"], "1", "a.jpg")
            with mock.patch("igpub.state._sync", side_effect=OSError("disk")), self.assertRaises(LedgerError):
                Ledger(path).claim(["new"], "9", "b.jpg", {})
            self.assertEqual(list(Ledger(path).data["published"]), ["old"])
            self.assertEqual(sorted(p.name for p in Path(d).iterdir()), ["p.json", "p.json.lock"])

    def test_disk_that_cannot_sync_folders_still_records(self):
        def sync(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError("not supported")
        with tempfile.TemporaryDirectory() as d, mock.patch("igpub.state._sync", sync):
            Ledger(Path(d) / "p.json").add(["abc"], "1", "a.jpg")
            self.assertTrue(Ledger(Path(d) / "p.json").has("abc"))

    def test_undecodable_file_name_is_still_recorded(self):
        with tempfile.TemporaryDirectory() as d:
            Ledger(Path(d) / "p.json").add(["abc"], "1", "a\udcff.jpg")
            self.assertTrue(Ledger(Path(d) / "p.json").has("abc"))

    def test_linked_ledger_stays_a_link(self):
        with tempfile.TemporaryDirectory() as d:
            real, link = Path(d) / "real" / "p.json", Path(d) / "p.json"
            real.parent.mkdir()
            real.write_text('{"published": {}}')
            link.symlink_to(real)
            Ledger(link).add(["a", "b"], "1", "carousel")
            self.assertTrue(link.is_symlink())
            self.assertTrue(Ledger(real).has("a") and Ledger(real).has("b"))

    def test_lock_held_by_another_program_stops(self):
        import fcntl
        with tempfile.TemporaryDirectory() as d:
            led = Ledger(Path(d) / "p.json")
            led.check_writable()
            with open(Path(d) / "p.json.lock", "r+") as f:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(LedgerError):
                    led.check_writable()
                with mock.patch("igpub.state.time.monotonic", side_effect=[0, 61]), self.assertRaises(LedgerError):
                    led.add(["abc"], "1", "a.jpg")
                self.assertFalse(led.path.exists())
            led.check_writable()

    def test_dangling_folder_link_is_not_a_first_run(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "folder").symlink_to(Path(d) / "moved")
            with self.assertRaises(LedgerError):
                Ledger(Path(d) / "folder" / "p.json")
            self.assertFalse((Path(d) / "moved").exists())


class FakeHttp:
    """Records requests and answers from a script of (status, payload)."""

    def __init__(self, answers):
        self.answers, self.calls = list(answers), []

    def __call__(self, method, url, data=None, headers=None, timeout=60):
        self.calls.append((method, url, data))
        answer = self.answers.pop(0)
        if isinstance(answer, BaseException):
            raise answer
        status, payload = answer
        return status, payload if isinstance(payload, bytes) else json.dumps(payload).encode()


class ClientTest(unittest.TestCase):
    def setUp(self):
        self.cfg = config.parse(cfg_dict(options={}))

    def test_single_photo_sequence(self):
        h = FakeHttp([(200, {"id": "C1"}), (200, {"status_code": "IN_PROGRESS"}),
                      (200, {"status_code": "FINISHED"}), (200, {"id": "M1"})])
        sleeps = []
        c = Client(self.cfg, "TOKEN123456", h, sleep=sleeps.append)
        cid = c.create_container("https://x/y.jpg", "hello")
        c.wait_finished(cid)
        self.assertEqual(c.publish(cid), "M1")
        self.assertEqual(sleeps, [60])
        method, url, data = h.calls[0]
        self.assertEqual(method, "POST")
        self.assertIn("/17841400000000000/media", url)
        self.assertIn(b"image_url=https%3A%2F%2Fx%2Fy.jpg", data)
        self.assertIn(b"caption=hello", data)
        self.assertNotIn("TOKEN123456", url)           # the token travels in the body of a POST

    def test_error_is_reported_without_token(self):
        h = FakeHttp([(400, {"error": {"message": "bad TOKEN123456 value", "code": 190}})])
        with self.assertRaises(InstagramError) as cm:
            Client(self.cfg, "TOKEN123456", h).account()
        self.assertNotIn("TOKEN123456", str(cm.exception))
        self.assertIn("190", str(cm.exception))

    def test_container_error_and_timeout(self):
        h = FakeHttp([(200, {"status_code": "ERROR"})])
        with self.assertRaises(InstagramError):
            Client(self.cfg, "TOKEN123456", h).wait_finished("C1")
        h = FakeHttp([(200, {"status_code": "IN_PROGRESS"})] * self.cfg.poll_tries)
        with self.assertRaises(InstagramError):
            Client(self.cfg, "TOKEN123456", h, sleep=lambda s: None).wait_finished("C1")

    def test_non_json_response(self):
        with self.assertRaises(InstagramError):
            Client(self.cfg, "TOKEN123456", FakeHttp([(502, b"<html>")])).account()


class CliTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.photo = self.dir / "a.jpg"
        self.photo.write_bytes(JPEG)
        self.conf = self.dir / "config.toml"
        self.conf.write_text('[instagram]\nuser_id = "17841400000000000"\n'
                             '[storage]\nendpoint = "https://acc.r2.cloudflarestorage.com"\n'
                             'region = "auto"\nbucket = "my-bucket"\n', encoding="utf-8")
        self.state = self.dir / "state.json"
        self.env = mock.patch.dict(os.environ, {"IGPUB_ACCESS_TOKEN": "TOKEN123456",
                                                "IGPUB_S3_ACCESS_KEY": "AK", "IGPUB_S3_SECRET_KEY": "SK"})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.state_patch = mock.patch.object(cli, "DEFAULT_STATE", self.state)
        self.state_patch.start()
        self.addCleanup(self.state_patch.stop)
        legacy = mock.patch.object(cli, "LEGACY_STATE", self.dir / "legacy" / "p.json")   # never the real one: it is moved
        legacy.start()
        self.addCleanup(legacy.stop)

    def run_cli(self, *argv):
        return cli.main(["--config", str(self.conf), *argv])

    def test_dry_run_touches_nothing(self):
        with mock.patch.object(cli, "http", side_effect=AssertionError("network")):
            self.assertEqual(self.run_cli("publish", str(self.photo), "--dry-run"), 0)
        self.assertFalse(self.state.exists())

    def test_publish_and_no_duplicates(self):
        fake = FakeHttp([(200, b""),                         # PUT upload
                         (200, {"id": "C1"}), (200, {"status_code": "FINISHED"}), (200, {"id": "M1"}),
                         (204, b"")])                        # DELETE
        with mock.patch.object(cli, "http", fake):
            self.assertEqual(self.run_cli("publish", str(self.photo), "--caption", "hi"), 0)
        methods = [c[0] for c in fake.calls]
        self.assertEqual(methods, ["PUT", "POST", "GET", "POST", "DELETE"])
        self.assertTrue(fake.calls[0][1].startswith("https://acc.r2.cloudflarestorage.com/my-bucket/igpub/"))
        self.assertIn("M1", self.state.read_text())
        with mock.patch.object(cli, "http", side_effect=AssertionError("network")):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 0)    # already published: no calls

    def test_unwritable_ledger_stops_before_any_upload(self):
        with mock.patch("igpub.state.tempfile.TemporaryFile", side_effect=PermissionError), \
                mock.patch.object(cli, "http", side_effect=AssertionError("network")):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)

    def test_dangling_ledger_link_is_not_a_first_run(self):
        self.state.symlink_to(self.photo.parent / "unmounted" / "p.json")
        with mock.patch.object(cli, "http", side_effect=AssertionError("network")):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)

    def test_unrecorded_post_says_it_went_out(self):
        fake = FakeHttp([(200, b""), (200, {"id": "C1"}), (200, {"status_code": "FINISHED"}), (200, {"id": "M1"}),
                         (204, b"")])
        err, write, writes = io.StringIO(), Ledger._write, []

        def fails_once_the_post_is_out(ledger, target):
            writes.append(1)
            if len(writes) > 1:
                raise OSError
            write(ledger, target)
        with mock.patch.object(cli, "http", fake), mock.patch.object(Ledger, "_write", fails_once_the_post_is_out), \
                contextlib.redirect_stderr(err):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)
        self.assertIn("WAS published (media id M1)", err.getvalue())
        self.assertTrue(Ledger(self.state).has(files.sha256(self.photo)))   # the next run still skips it

    def test_nothing_goes_out_when_it_cannot_be_recorded_first(self):
        with mock.patch.object(Ledger, "_write", side_effect=OSError):
            code, _, fake = self.publish_with(*self.READY, (204, b""))
        self.assertEqual(code, 1)
        self.assertEqual(self.sent(fake), 0)

    def test_failed_ledger_move_stops_publishing(self):
        old = self.photo.parent / "old.json"
        old.write_text('{"published": {}}')
        with mock.patch.dict("os.environ"), mock.patch.object(cli, "LEGACY_STATE", old), \
                mock.patch.object(cli, "migrate_legacy_state"), \
                mock.patch.object(cli, "http", side_effect=AssertionError("network")):
            cli.os.environ.pop("IGPUB_STATE", None)
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)

    def test_dangling_legacy_ledger_is_not_a_first_run(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old" / "p.json", Path(d) / "new.json"
            old.parent.symlink_to(Path(d) / "not-mounted")
            with mock.patch.dict("os.environ"), mock.patch.object(cli, "LEGACY_STATE", old), \
                    mock.patch.object(cli, "DEFAULT_STATE", new), \
                    mock.patch.object(cli, "http", side_effect=AssertionError("network")):
                cli.os.environ.pop("IGPUB_STATE", None)
                self.assertEqual(self.run_cli("publish", str(self.photo)), 1)

    def test_failure_cleans_up_object(self):
        fake = FakeHttp([(200, b""), (400, {"error": {"message": "nope", "code": 100}}), (204, b"")])
        with mock.patch.object(cli, "http", fake):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)
        self.assertEqual([c[0] for c in fake.calls][-1], "DELETE")
        self.assertFalse(self.state.exists())

    def test_missing_secret(self):
        with mock.patch.dict(os.environ, {"IGPUB_ACCESS_TOKEN": ""}), \
                mock.patch("igpub.secrets._keychain", return_value=None):
            self.assertEqual(self.run_cli("check"), 1)

    def publish_with(self, *answers, args=(), photos=None):
        fake, err = FakeHttp(answers), io.StringIO()
        with mock.patch.object(cli, "http", fake), mock.patch.object(Client.__init__, "__defaults__", (lambda s: None,)), \
                contextlib.redirect_stderr(err):
            code = self.run_cli("publish", *map(str, photos or [self.photo]), *args)
        return code, err.getvalue(), fake

    READY = [(200, b""), (200, {"id": "C1"}), (200, {"status_code": "FINISHED"})]

    def test_lost_answer_but_published_is_recorded(self):
        lost = [TimeoutError("timed out"), (503, b"<html>"), (500, {"error": {"code": 2, "message": "x"}}),
                (200, {}), (200, {"id": None}), (200, []), (400, {"error": {"code": 9007, "message": "x"}})]
        for answer in lost:
            with self.subTest(answer=answer):
                self.state.unlink(missing_ok=True)
                code, err, _ = self.publish_with(*self.READY, answer, (200, {"status_code": "PUBLISHED"}), (204, b""))
                self.assertEqual(code, 0, err)
                self.assertTrue(Ledger(self.state).has(files.sha256(self.photo)))

    def test_unknown_outcome_is_recorded_and_stops(self):
        other = self.dir / "b.jpg"
        other.write_bytes(JPEG + b"1")
        code, err, fake = self.publish_with(*self.READY, *[TimeoutError("TOKEN123456")] * 5, (204, b""), photos=[self.dir])
        self.assertEqual(code, 1)
        self.assertIn("could not be confirmed", err)
        self.assertNotIn("TOKEN123456", err)
        self.assertEqual(sum(c[1].endswith("/media_publish") for c in fake.calls), 1)
        ledger = Ledger(self.state)
        self.assertTrue(ledger.has(files.sha256(self.photo)))
        self.assertFalse(ledger.has(files.sha256(other)))

    def test_interrupt_while_publishing_is_recorded(self):
        with self.assertRaises(KeyboardInterrupt):
            self.publish_with(*self.READY, KeyboardInterrupt(), (204, b""))
        self.assertTrue(Ledger(self.state).has(files.sha256(self.photo)))

    @staticmethod
    def sent(fake):
        return sum(c[1].endswith("/media_publish") for c in fake.calls)

    def test_refused_post_leaves_the_record_as_it_was(self):
        digest = files.sha256(self.photo)
        refused = [(400, {"error": {"code": 9, "message": "limit"}}), (200, {"status_code": "FINISHED"})]
        failed = [TimeoutError(), (200, {"status_code": "ERROR"})]
        for answers in (refused, failed):
            code, _, _ = self.publish_with(*self.READY, *answers, (204, b""))
            self.assertEqual(code, 1)
            self.assertFalse(Ledger(self.state).has(digest))
        Ledger(self.state).add([digest], "900", "a.jpg")
        self.publish_with(*self.READY, *refused, (204, b""), args=("--again",))
        self.assertIn('"900"', self.state.read_text())

    def test_not_out_yet_or_unreadable_refusal_counts_as_unknown(self):
        finished = (200, {"status_code": "FINISHED"})
        for answers in ([TimeoutError()] + [finished] * 4,
                        [(400, {"error": {"code": None}})] + [TimeoutError()] * 4,
                        [(400, {"error": {"code": 4, "message": "limit"}}), TimeoutError()]):
            with self.subTest(answers=answers):
                self.state.unlink(missing_ok=True)
                code, err, _ = self.publish_with(*self.READY, *answers, (204, b""))
                self.assertEqual(code, 1)
                self.assertIn("could not be confirmed", err)
                self.assertIn("publish only a.jpg again with --again", err)
                self.assertTrue(Ledger(self.state).has(files.sha256(self.photo)))

    def test_instagrams_own_trouble_is_not_a_refusal(self):
        for code in (1, 2, -1):
            with self.subTest(code=code):
                self.state.unlink(missing_ok=True)
                rc, err, fake = self.publish_with(*self.READY, (400, {"error": {"code": code, "message": "x"}}),
                                                  *[(200, {"status_code": "FINISHED"})] * 4, (204, b""))
                self.assertEqual(rc, 1)
                self.assertIn("could not be confirmed", err)
                self.assertEqual(self.sent(fake), 1)
                self.assertIn("unconfirmed:C1", self.state.read_text())

    def test_recorded_before_the_request_so_a_crash_cannot_post_twice(self):
        digest, seen = files.sha256(self.photo), []

        class Spy(FakeHttp):
            def __call__(spy, method, url, *a, **k):
                if url.endswith("/media_publish"):
                    seen.append(Ledger(self.state).has(digest))
                return super().__call__(method, url, *a, **k)
        with mock.patch.object(cli, "http", Spy([*self.READY, (200, {"id": "M1"}), (204, b"")])):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 0)
        self.assertEqual(seen, [True])
        self.assertIn('"M1"', self.state.read_text())

    def test_photo_published_by_the_app_meanwhile_is_not_sent(self):
        digest = files.sha256(self.photo)

        class App(FakeHttp):
            def __call__(app, method, url, *a, **k):
                if method == "PUT":
                    Ledger(self.state).add([digest], "777", "a.jpg")
                return super().__call__(method, url, *a, **k)
        for args in ((), ("--again",)):
            self.state.unlink(missing_ok=True)
            fake = App([*self.READY, (204, b"")])
            with mock.patch.object(cli, "http", fake):
                self.assertEqual(self.run_cli("publish", str(self.photo), *args), 1)
            self.assertEqual(self.sent(fake), 0)
            self.assertIn('"777"', self.state.read_text())

    def test_refusal_keeps_what_another_program_recorded_since(self):
        digest = files.sha256(self.photo)

        class App(FakeHttp):
            def __call__(app, method, url, *a, **k):
                if url.endswith("/media_publish"):
                    Ledger(self.state).add([digest], "777", "a.jpg")
                return super().__call__(method, url, *a, **k)
        with mock.patch.object(cli, "http", App([*self.READY, (400, {"error": {"code": 9}}), (200, {"status_code": "FINISHED"}), (204, b"")])):
            self.assertEqual(self.run_cli("publish", str(self.photo)), 1)
        self.assertIn('"777"', self.state.read_text())

    def test_carousel_is_claimed_and_given_back_whole(self):
        other = self.dir / "b.jpg"
        other.write_bytes(JPEG + b"1")
        digests, seen = [files.sha256(self.photo), files.sha256(other)], []
        Ledger(self.state).add(digests[1:], "900", "b.jpg")

        class Spy(FakeHttp):
            def __call__(spy, method, url, *a, **k):
                if url.endswith("/media_publish"):
                    seen.append(Ledger(self.state).media_ids(digests))
                return super().__call__(method, url, *a, **k)
        fake = Spy([*self.READY, *self.READY, (200, {"id": "C3"}), (200, {"status_code": "FINISHED"}),
                    (400, {"error": {"code": 9}}), (200, {"status_code": "FINISHED"}), (204, b""), (204, b"")])
        with mock.patch.object(cli, "http", fake):
            self.assertEqual(self.run_cli("publish", str(self.dir), "--carousel", "--again"), 1)
        self.assertEqual(seen, [dict.fromkeys(digests, "unconfirmed:C3")])
        self.assertEqual(Ledger(self.state).media_ids(digests), {digests[1]: "900"})

    def test_unconfirmed_photo_is_not_called_published(self):
        Ledger(self.state).add([files.sha256(self.photo)], "unconfirmed:C1", "a.jpg")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.publish_with()
        self.assertIn("could not be confirmed", out.getvalue())
        self.assertNotIn("already published", out.getvalue())
        self.assertIn("publish only a.jpg again", out.getvalue())
        Ledger(self.state).add([files.sha256(self.photo)], "unconfirmed:C1", "carousel")
        with contextlib.redirect_stdout(out):
            self.publish_with()
        self.assertIn("publish the same photos again", out.getvalue())

    def test_damaged_row_does_not_crash(self):
        self.state.write_text(json.dumps({"published": {files.sha256(self.photo): "x"}}))
        self.assertEqual(self.publish_with()[0], 0)
        self.assertEqual(self.publish_with(*self.READY, (200, {"id": "M1"}), (204, b""), args=("--again",))[0], 0)

    def test_photo_changed_during_the_run_is_not_sent(self):
        other = self.dir / "b.jpg"
        other.write_bytes(JPEG + b"1")

        class Export(FakeHttp):
            def __call__(spy, method, url, *a, **k):
                if url.endswith("/media_publish"):
                    other.write_bytes(JPEG + b"2")
                return super().__call__(method, url, *a, **k)
        fake, err = Export([*self.READY, (200, {"id": "M1"}), (204, b"")]), io.StringIO()
        with mock.patch.object(cli, "http", fake), contextlib.redirect_stderr(err):
            self.assertEqual(self.run_cli("publish", str(self.dir)), 1)
        self.assertEqual(sum(c[0] == "PUT" for c in fake.calls), 1)
        self.assertIn("b.jpg changed", err.getvalue())

    def test_error_text_has_no_signed_url(self):
        answer = (400, {"error": {"code": 9004, "message": "cannot fetch https://acc.example.com/x?X-Amz-Signature=abc now"}})
        _, err, _ = self.publish_with((200, b""), answer, (204, b""))
        self.assertIn("cannot fetch", err)
        self.assertNotIn("X-Amz", err)

    def test_caption_file_formats(self):
        side = self.photo.with_suffix(".txt")
        side.write_bytes("\ufeffone\r\ntwo".encode())
        self.assertEqual(files.caption_for(self.photo, None, ""), "one\ntwo")
        side.write_bytes("caption".encode("utf-16"))      # would go out as garbage
        code, err, fake = self.publish_with()
        self.assertEqual((code, fake.calls), (2, []), err)

    def test_same_photo_twice_is_published_once(self):
        copy = self.dir / "copy.jpg"
        copy.write_bytes(JPEG)
        for args in ((), ("--again",)):
            code, err, fake = self.publish_with(*self.READY, (200, {"id": "M1"}), (204, b""),
                                                photos=[self.photo, self.photo, copy], args=args)
            self.assertEqual(code, 0, err)
            self.assertEqual(sum(c[1].endswith("/media_publish") for c in fake.calls), 1)

    def test_network_and_format_errors_are_reported_cleanly(self):
        for answers in ([OSError("unreachable")], [(200, b""), (200, []), (204, b"")], [(200, b""), (200, {}), (204, b"")]):
            with self.subTest(answers=answers):
                code, err, _ = self.publish_with(*answers)
                self.assertEqual(code, 1)
                self.assertTrue(err.startswith("error: "), err)

    def test_too_long_caption_file_stops_instead_of_being_ignored(self):
        self.photo.with_suffix(".txt").write_text("a" * 30_000)
        code, err, fake = self.publish_with()
        self.assertEqual((code, fake.calls), (2, []), err)

    def test_carousel_needs_two_photos(self):
        self.assertEqual(self.run_cli("publish", str(self.photo), "--carousel", "--dry-run"), 2)


if __name__ == "__main__":
    unittest.main()


class LegacyMigrationTest(unittest.TestCase):
    def test_state_moves_from_old_location(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old" / "p.json", Path(d) / "new" / "p.json"
            old.parent.mkdir()
            old.write_text('{"published": {"abc": {"media_id": "1", "file": "a.jpg", "at": "x"}}}')
            cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(new).has("abc"))
            self.assertFalse(old.exists())
            self.assertEqual(new.stat().st_mode & 0o777, 0o600)

    def test_old_file_goes_only_after_the_new_one_and_its_folder_are_synced(self):
        with tempfile.TemporaryDirectory() as d:
            old, new, seen = Path(d) / "old.json", Path(d) / "new" / "p.json", []
            old.write_text('{"published": {"abc": {}}}')

            def sync(fd):
                seen.append(("folder" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file", new.exists(), old.exists()))
            with mock.patch("igpub.state._sync", sync):
                cli.migrate_legacy_state(old, new)
            self.assertEqual(seen, [("file", False, True), ("folder", True, True)])
            self.assertFalse(old.exists())
            self.assertEqual([p.name for p in new.parent.iterdir()], ["p.json"])

    def test_old_file_stays_when_the_new_one_cannot_be_written(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old.json", Path(d) / "new" / "p.json"
            old.write_text('{"published": {"abc": {}}}')
            with mock.patch("igpub.state._sync", side_effect=OSError("disk")):
                cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(old).has("abc"))
            self.assertEqual(list(new.parent.iterdir()), [])

    def test_old_file_stays_when_the_folder_cannot_be_synced(self):
        def sync(fd):
            if stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError("not supported")
        with tempfile.TemporaryDirectory() as d, mock.patch("igpub.state._sync", sync):
            old, new = Path(d) / "old.json", Path(d) / "new" / "p.json"
            old.write_text('{"published": {"abc": {}}}')
            cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(new).has("abc"))
            self.assertTrue(Ledger(old).has("abc"))

    def test_record_written_by_another_program_during_the_move_is_kept(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old.json", Path(d) / "new" / "p.json"
            old.write_text('{"published": {"abc": {}}}')

            def app_was_faster(fd):   # after the check, before the new file is put in place
                if not new.exists():
                    new.write_text('{"published": {"abc": {}, "just posted": {}}}')
            with mock.patch("igpub.state._sync", app_was_faster):
                cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(new).has("just posted"))
            self.assertTrue(old.exists())    # same as Ledger.swift
            self.assertEqual([p.name for p in new.parent.iterdir()], ["p.json"])

    def test_move_stops_on_a_disk_without_hard_links(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old.json", Path(d) / "new" / "p.json"
            old.write_text('{"published": {"abc": {}}}')
            with mock.patch("os.link", side_effect=OSError(errno.ENOTSUP, "not supported")), \
                    self.assertRaisesRegex(LedgerError, "hard link.*by hand"):
                cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(old).has("abc"))
            self.assertEqual(list(new.parent.iterdir()), [])

    def test_state_keeps_existing_new_file(self):
        with tempfile.TemporaryDirectory() as d:
            old, new = Path(d) / "old.json", Path(d) / "new.json"
            old.write_text('{"published": {"old": {}}}')
            new.write_text('{"published": {"new": {}}}')
            cli.migrate_legacy_state(old, new)
            self.assertTrue(Ledger(new).has("new"))
            self.assertTrue(old.exists())

    def test_keychain_falls_back_to_legacy_service(self):
        from igpub import secrets
        calls = []

        def fake(service, account):
            calls.append(service)
            return "tok" if service == "igpub" else None
        secrets._bundle = None
        with mock.patch("igpub.secrets._lookup", side_effect=fake):
            self.assertEqual(secrets._keychain("access_token"), "tok")
        secrets._bundle = None
        self.assertEqual(calls, ["img_to_ig", "img_to_ig", "igpub"])   # bundle, single item, legacy item

    def test_keychain_reads_bundle_once(self):
        from igpub import secrets
        secrets._bundle = None
        calls = []

        def fake(service, account):
            calls.append((service, account))
            return '{"access_token": "t", "s3_access_key": "a"}' if account == "bundle" else None
        try:
            with mock.patch("igpub.secrets._lookup", side_effect=fake):
                self.assertEqual(secrets._keychain("access_token"), "t")
                self.assertEqual(secrets._keychain("s3_access_key"), "a")
            self.assertEqual(calls, [("img_to_ig", "bundle")])
        finally:
            secrets._bundle = None
