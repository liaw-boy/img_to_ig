"""Instagram Content Publishing API: container -> (wait) -> publish."""
import json
import re
import time
from typing import Callable
from urllib.parse import urlencode

from .config import Config
from .net import Http
from .secrets import redact


class InstagramError(Exception):
    pass


class UnconfirmedPost(InstagramError):
    """The answer to the publish request was lost and Instagram did not confirm either way: the post may be out."""


TRANSIENT_CODES = ("1", "2", "-1")   # Instagram had a problem of its own: says nothing about whether the post is out


class Client:
    def __init__(self, cfg: Config, token: str, http: Http, sleep: Callable[[float], None] = time.sleep):
        self.cfg, self.token, self.http, self.sleep = cfg, token, http, sleep

    def _url(self, path: str) -> str:
        v = f"{self.cfg.api_version}/" if self.cfg.api_version else ""
        return f"https://{self.cfg.api_host}/{v}{path}"

    def _send(self, method: str, path: str, params: dict | None = None) -> "tuple[int, dict]":
        params = dict(params or {})
        params["access_token"] = self.token
        body = urlencode(params)
        status = 0
        try:
            if method == "GET":
                status, raw = self.http("GET", self._url(path) + "?" + body)
            else:
                status, raw = self.http(method, self._url(path), data=body.encode(),
                                        headers={"Content-Type": "application/x-www-form-urlencoded"})
            payload = json.loads(raw.decode("utf-8", "replace") or "{}")
            if not isinstance(payload, dict):
                raise ValueError("not an object")
        except ValueError:
            raise InstagramError(f"unexpected response from Instagram (HTTP {status})") from None
        except Exception as e:
            raise InstagramError(redact(f"request failed: {e}", self.token)) from None
        return status, payload

    def _checked(self, status: int, payload: dict) -> dict:
        if status >= 400 or "error" in payload:
            err = payload["error"] if isinstance(payload.get("error"), dict) else {}
            # Meta sometimes echoes the image URL, and ours is a signed URL.
            msg = redact(re.sub(r"https?://[^\s\"')]+", "<url>", str(err.get("message", "request rejected"))), self.token)
            raise InstagramError(f"Instagram error {err.get('code', status)}: {msg}")
        return payload

    def _call(self, method: str, path: str, params: dict | None = None) -> dict:
        return self._checked(*self._send(method, path, params))

    @staticmethod
    def _id(payload: dict) -> str:
        value = payload.get("id")
        if not isinstance(value, (str, int)) or not str(value).isalnum():
            raise InstagramError("Instagram answered without a valid id")
        return str(value)

    def account(self) -> dict:
        return self._call("GET", self.cfg.ig_user_id, {"fields": "username"})

    def publishing_limit(self) -> dict:
        return self._call("GET", f"{self.cfg.ig_user_id}/content_publishing_limit",
                          {"fields": "quota_usage,config"})

    def create_container(self, image_url: str, caption: str = "", carousel_item: bool = False) -> str:
        params = {"image_url": image_url}
        if carousel_item:
            params["is_carousel_item"] = "true"
        elif caption:
            params["caption"] = caption
        return self._id(self._call("POST", f"{self.cfg.ig_user_id}/media", params))

    def create_carousel(self, children: list[str], caption: str = "") -> str:
        params = {"media_type": "CAROUSEL", "children": ",".join(children)}
        if caption:
            params["caption"] = caption
        return self._id(self._call("POST", f"{self.cfg.ig_user_id}/media", params))

    def wait_finished(self, container_id: str) -> None:
        """Polls the container (the docs suggest once a minute, at most five minutes)."""
        for attempt in range(self.cfg.poll_tries):
            status = self._call("GET", container_id, {"fields": "status_code"}).get("status_code")
            if status in ("FINISHED", "PUBLISHED"):
                return
            if status in ("ERROR", "EXPIRED"):
                raise InstagramError(f"container {status}")
            if attempt + 1 < self.cfg.poll_tries:
                self.sleep(self.cfg.poll_seconds)
        raise InstagramError("container was not ready in time")

    def publish(self, container_id: str) -> str:
        """Returns the media id, or "published:<container>" when only the container says the post is out.

        A lost or garbled answer is not a failure: the post may be out, so the container is asked before saying so.
        """
        refused = False
        try:
            status, payload = self._send("POST", f"{self.cfg.ig_user_id}/media_publish", {"creation_id": container_id})
            err = payload.get("error")
            code = str(err.get("code")) if isinstance(err, dict) else ""
            refused = status < 500 and code.lstrip("-").isdigit() and code not in TRANSIENT_CODES
            return self._id(self._checked(status, payload))
        except InstagramError as e:
            state = self._state_after_publish(container_id, (0,) if refused else (0, 2, 5, 10))
            if state == "PUBLISHED":
                return f"published:{container_id}"
            if state in ("ERROR", "EXPIRED") or (refused and state):   # a refusal nobody could check is not proof
                raise
            raise UnconfirmedPost(str(e)) from None   # FINISHED too: the request may still be on its way through Instagram

    def _state_after_publish(self, container_id: str, waits: "tuple[int, ...]") -> "str | None":
        """The last answer about the container; None when it could not be asked."""
        state = None
        for wait in waits:
            if wait:
                self.sleep(wait)
            try:
                state = self._call("GET", container_id, {"fields": "status_code"}).get("status_code")
            except InstagramError:
                state = None
            if state in ("PUBLISHED", "ERROR", "EXPIRED"):
                break
        return state
