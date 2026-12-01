#!/usr/bin/env python3
"""Persistence checks: run after the container has been restarted.

Uses the state written by tests/integration.py to confirm that, with /data on
persistent storage, competition data (TiDB/MySQL), uploaded attachments and
notebook files all survive a restart.
"""

from __future__ import annotations

import hashlib
import http.cookiejar
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:18080").rstrip("/")
JUPYTER_TOKEN = os.environ["JUPYTER_TOKEN"]
STATE_PATH = os.environ.get("STATE_PATH", "tests/.artifacts/state.json")
NOTEBOOK_CONTENT = "persist-me-across-restart"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Client:
    def __init__(self) -> None:
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.jar), NoRedirect()
        )

    def cookie(self, name: str):
        for cookie in self.jar:
            if cookie.name == name:
                return cookie
        return None

    def request(self, method, path, data=None, headers=None, timeout=60):
        hdrs = dict(headers or {})
        payload = data
        if isinstance(data, dict):
            payload = urllib.parse.urlencode(data).encode()
            hdrs.setdefault("Content-Type", "application/x-www-form-urlencoded")
        req = urllib.request.Request(BASE + path, data=payload, headers=hdrs, method=method)
        try:
            with self.opener.open(req, timeout=timeout) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read()


def main() -> int:
    with open(STATE_PATH, encoding="utf-8") as handle:
        state = json.load(handle)

    failures = []

    def check(name: str, ok: bool, detail: str = "") -> None:
        print(("PASS  " if ok else "FAIL  ") + name + (f"  [{detail}]" if detail and not ok else ""))
        if not ok:
            failures.append(name)

    authed = Client()
    authed.request(
        "GET", "/lab?token=" + urllib.parse.quote(JUPYTER_TOKEN), headers={}
    )

    code, body = authed.request(
        "GET", "/api/contents/" + urllib.parse.quote(NOTEBOOK_CONTENT + ".txt", safe="")
    )
    check(
        "a notebook file survives a restart",
        code == 200,
        f"status={code}",
    )

    # Attachments need an authenticated CTFd session (the browser flow sends a
    # hidden nonce, so reuse the login form).
    ctf = Client()
    code, body = ctf.request("GET", "/ctf/login")
    import re

    nonce = re.search(rb'name="nonce"[^>]*value="([^"]+)"', body)
    code, _ = ctf.request(
        "POST",
        "/ctf/login",
        {
            "name": os.environ.get("CTF_PLAYER_NAME", "integration-player"),
            "password": os.environ.get("CTF_PLAYER_PASSWORD", "IntegrationPlayer!23"),
            "nonce": nonce.group(1).decode() if nonce else "",
        },
    )
    check("the test player can log in after a restart", code == 302, f"status={code}")

    if state.get("file_location"):
        location = urllib.parse.quote(state["file_location"], safe="/")
        code, body = ctf.request("GET", f"/ctf/files/{location}")
        check(
            "an uploaded attachment survives a restart",
            code == 200
            and hashlib.sha1(body).hexdigest() == state.get("attachment_sha1"),
            f"status={code}",
        )

    code, body = ctf.request("GET", "/ctf/api/v1/scoreboard")
    check(
        "scores survive a restart (database outlives the container)",
        code == 200 and state.get("player_name", "").encode() in body,
        f"status={code}",
    )

    print()
    if failures:
        print(f"{len(failures)} persistence checks failed")
        return 1
    print("all persistence checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
