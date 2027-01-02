#!/usr/bin/env python3
"""離線彩排：跑真正的 igpub 指令，但 Instagram 與儲存空間換成假的，連線與子程序(鑰匙圈)全部擋掉。

    rehearse.py --home <暫存資料夾> publish <照片或資料夾> [--dry-run ...]   # 參數跟 igpub 一樣
    rehearse.py break                                                    # 自動跑「弄壞它」，全過才回 0

每次呼叫(種類、文案、容器)記在 <home>/calls.log，一行一筆 JSON。假 Instagram 的反應寫在 <home>/reply：
ok、400、html、crash-before(發佈前程式被殺)、crash-after(對方已發佈，還沒記下來就被殺)、lost(已發佈但回應沒回來)、second-fails。
"""
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
from urllib.parse import parse_qsl, urlsplit

ROOT = pathlib.Path(__file__).resolve().parents[3]
CONFIG = """[instagram]
user_id = "17841400000000000"
[storage]
endpoint = "https://storage.example.invalid"
region = "auto"
bucket = "fake-bucket"
"""


def read_calls(home: pathlib.Path) -> list:
    log = home / "calls.log"
    return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()] if log.exists() else []


def run(home: pathlib.Path, argv: list) -> int:
    (home / "config.toml").write_text(CONFIG)
    os.environ.update(HOME=str(home), IGPUB_STATE=str(home / "published.json"), IGPUB_CONFIG=str(home / "config.toml"),
                      IGPUB_ACCESS_TOKEN="fake", IGPUB_S3_ACCESS_KEY="fake", IGPUB_S3_SECRET_KEY="fake")

    def no_way_out(event, args):
        if event.startswith("socket.") or event in ("subprocess.Popen", "os.system", "os.posix_spawn", "os.exec", "os.fork"):
            print(f"[rehearse] BLOCKED {event}", flush=True)
            raise OSError("rehearse: blocked")
    sys.addaudithook(no_way_out)

    sys.path.insert(0, str(ROOT))
    from igpub import cli

    def fake_http(method, url, data=None, headers=None, timeout=60):
        what = "publish" if "/media_publish" in url else {"PUT": "upload", "DELETE": "delete", "GET": "status"}.get(method, "create")
        nth = sum(call["what"] == what for call in read_calls(home)) + 1
        call = {"what": what, "id": f"{what}-{nth}"}
        if what == "upload":
            call.update(path=urlsplit(url).path, photo=data[4:5].decode("latin-1"))
        elif what == "status":
            call["container"] = urlsplit(url).path.rsplit("/", 1)[-1]
        elif method == "POST":
            call.update((k, v) for k, v in parse_qsl(data.decode()) if k != "access_token")
        with open(home / "calls.log", "a", encoding="utf-8") as log:
            log.write(json.dumps(call, ensure_ascii=False) + "\n")
        reply = (home / "reply").read_text().strip() if (home / "reply").exists() else "ok"
        if what == "publish":
            if reply == "crash-after":
                os.kill(os.getpid(), signal.SIGKILL)
            if reply == "lost":
                raise TimeoutError("timed out")
        if what == "status":
            if reply == "crash-before":
                os.kill(os.getpid(), signal.SIGKILL)
            return 200, b'{"status_code": "FINISHED"}'
        if what == "create" and (reply == "400" or (reply == "second-fails" and nth == 2)):
            return 400, b'{"error": {"code": 100, "message": "rejected"}}'
        if what == "create" and reply == "html":
            return 502, b"<html>bad gateway</html>"
        return 200, json.dumps({"id": call["id"]}).encode()

    cli.http = fake_http
    return cli.main(argv)


class Box:
    """一個全新的暫存環境：兩張虛構照片(文案不同)、自己的帳本與呼叫紀錄。"""

    def __init__(self):
        self.home = pathlib.Path(tempfile.mkdtemp(prefix="rehearse-"))
        self.photos = self.home / "photos"
        self.photos.mkdir()
        for name in ("a", "b"):
            (self.photos / f"{name}.jpg").write_bytes(b"\xff\xd8\xff\xe0" + name.encode() * 64 + b"\xff\xd9")
            (self.photos / f"{name}.txt").write_text(f"文案 {name}", encoding="utf-8")

    def igpub(self, *argv: str, reply: str = "ok"):
        (self.home / "reply").write_text(reply)
        r = subprocess.run([sys.executable, __file__, "--home", str(self.home), *argv],
                           capture_output=True, text=True, timeout=60)
        assert "BLOCKED" not in r.stdout and "Traceback" not in r.stderr, r.stdout + r.stderr
        return r

    def count(self, what: str) -> int:
        return sum(call["what"] == what for call in read_calls(self.home))

    def posted(self) -> list:
        """依序列出對外看到的貼文：(哪幾張照片, 文案)。從 creation_id 查回容器，再查回上傳的照片。"""
        calls = read_calls(self.home)
        made = {call["id"]: call for call in calls if call["what"] == "create"}
        photo = {call["path"]: call["photo"] for call in calls if call["what"] == "upload"}
        posts = []
        ready = set()
        for call in calls:
            if call["what"] == "status":
                ready.add(call["container"])
            if call["what"] == "publish":
                post = made[call["creation_id"]]
                assert call["creation_id"] in ready, "發佈前沒有先確認容器處理好了"
                items = [made[child] for child in post["children"].split(",")] if "children" in post else [post]
                if "children" in post:
                    assert post.get("media_type") == "CAROUSEL", post
                    assert all(i.get("is_carousel_item") == "true" and i["id"] in ready for i in items), items
                else:
                    assert "is_carousel_item" not in post and "media_type" not in post, post
                posts.append(("".join(photo[urlsplit(item["image_url"]).path] for item in items), post.get("caption")))
        return posts

    def expect(self, **counts: int) -> None:
        got = {what: self.count(what) for what in counts}
        assert got == counts, f"expected {counts}, got {got}"


def check_same_photo_twice(box) -> None:
    for _ in range(2):
        assert box.igpub("publish", str(box.photos)).returncode == 0
    box.expect(publish=2, upload=2, delete=2)  # 兩張各一次，第二輪什麼都不送
    assert box.posted() == [("a", "文案 a"), ("b", "文案 b")], box.posted()


def check_carousel_twice(box) -> None:
    assert box.igpub("publish", str(box.photos), "--carousel").returncode == 0
    assert box.posted() == [("ab", "文案 a")], box.posted()  # 一則、照順序、用第一張的文案
    box.igpub("publish", str(box.photos), "--carousel")
    box.expect(publish=1, upload=2, delete=2)  # 重跑什麼都不送


def check_dry_run_sends_nothing(box) -> None:
    assert "dry run: 2 photo(s)" in box.igpub("publish", str(box.photos), "--dry-run").stdout
    box.expect(publish=0, upload=0)
    assert not (box.home / "published.json").exists()


def check_second_fails_then_rerun(box) -> None:
    assert box.igpub("publish", str(box.photos), reply="second-fails").returncode == 1
    box.expect(publish=1, upload=2, delete=2)
    assert box.igpub("publish", str(box.photos)).returncode == 0
    box.expect(publish=2, upload=3, delete=3)  # 第二輪只補第二張
    assert box.posted() == [("a", "文案 a"), ("b", "文案 b")], box.posted()


def check_killed_before_publish(box) -> None:
    assert box.igpub("publish", str(box.photos / "a.jpg"), reply="crash-before").returncode == -signal.SIGKILL
    box.expect(publish=0)
    assert box.igpub("publish", str(box.photos / "a.jpg")).returncode == 0
    box.expect(publish=1)


def check_error_replies(box) -> None:
    for reply in ("400", "html"):
        r = box.igpub("publish", str(box.photos / "a.jpg"), reply=reply)
        assert r.returncode == 1 and "error:" in r.stderr, r
    box.expect(publish=0, upload=2, delete=2)  # 失敗也要把暫存的照片刪掉


def check_damaged_ledger_stops(box) -> None:
    (box.home / "published.json").write_text("{broken")
    assert box.igpub("publish", str(box.photos)).returncode == 1
    box.expect(publish=0, upload=0)


def check_odd_files(box) -> None:
    (box.photos / "a.jpg").write_bytes(b"not a jpeg")
    (box.photos / "b.jpg").write_bytes(b"")
    assert "nothing to publish" in box.igpub("publish", str(box.photos)).stdout
    assert box.igpub("publish", str(box.photos), "--carousel").returncode == 2
    box.expect(publish=0, upload=0)


def known_risk() -> None:
    """不是通過條件：把已知會重複發的情況照實印出來。"""
    for reply in ("crash-after", "lost"):
        box = Box()
        box.igpub("publish", str(box.photos / "a.jpg"), reply=reply)
        box.igpub("publish", str(box.photos / "a.jpg"))
        print(f"KNOWN RISK {reply}: 對方已發佈但沒記下來，重跑後總共發了 {box.count('publish')} 次")


if __name__ == "__main__":
    if sys.argv[1:] == ["break"]:
        failed = 0
        for check in [f for name, f in list(globals().items()) if name.startswith("check_")]:
            box = Box()
            try:
                check(box)
                print(f"PASS {check.__name__}")
            except Exception as e:  # noqa: BLE001
                failed += 1
                print(f"FAIL {check.__name__}: {type(e).__name__} {e} (files: {box.home})")
        known_risk()
        print("ALL PASS" if not failed else f"{failed} FAILED")
        sys.exit(1 if failed else 0)
    if len(sys.argv) < 4 or sys.argv[1] != "--home":
        sys.exit(__doc__)
    home_dir = pathlib.Path(sys.argv[2]).resolve()
    if (not home_dir.is_dir() or home_dir.is_relative_to(ROOT)
            or pathlib.Path(tempfile.gettempdir()).resolve() not in home_dir.parents):
        sys.exit("--home 要是 mktemp -d 建的資料夾(系統暫存目錄底下、已經存在、在專案外面)")
    sys.exit(run(home_dir, sys.argv[3:]))
