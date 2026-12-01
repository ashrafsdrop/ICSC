#!/usr/bin/env python3
"""End-to-end integration test for the standalone Render CTFd image.

Talks to the running container over the public port exactly as a browser and
Render's edge would: root URL, setup/login/registration, static assets, the
REST API, uploads/downloads, scoring and Host-header validation.

Standard library only. Exit code 0 only when every check passed.

    BASE_URL=http://127.0.0.1:18082 \
    CTF_ADMIN_PASSWORD=... \
    STATE_PATH=tests/.artifacts/state-ctfd.json \
    python tests/integration-ctfd.py
"""

from __future__ import annotations

import base64
import hashlib
import http.cookiejar
import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:18082").rstrip("/")
ADMIN_NAME = "render-integration-admin"
ADMIN_EMAIL = "render-admin@example.test"
ADMIN_PASSWORD = os.environ.get("CTF_ADMIN_PASSWORD", "RenderAdmin!23")
PLAYER_NAME = "render-integration-player"
PLAYER_EMAIL = "render-player@example.test"
PLAYER_PASSWORD = "RenderPlayer!23"
FLAG = "flag{standalone_render_ctfd_ok}"
ATTACHMENT = b"standalone-render-attachment-0123456789\n"
STATE_PATH = os.environ.get("STATE_PATH", "tests/.artifacts/state-ctfd.json")

RESULTS: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail: str = "") -> bool:
    RESULTS.append((name, bool(ok), detail))
    line = ("PASS  " if ok else "FAIL  ") + name
    if detail and not ok:
        line += f"\n      -> {detail}"
    print(line, flush=True)
    return bool(ok)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D401
        return None


class Response:
    def __init__(self, status: int, headers, body: bytes):
        self.status = status
        self.headers = headers
        self.body = body

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", "replace")

    def header(self, name: str) -> str:
        return self.headers.get(name, "")

    def json(self):
        return json.loads(self.body.decode())


class Client:
    def __init__(self) -> None:
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(self.jar), NoRedirect()
        )

    def request(
        self,
        method: str,
        path: str,
        data=None,
        headers: dict | None = None,
        timeout: int = 60,
    ) -> Response:
        hdrs = dict(headers or {})
        payload = data
        if isinstance(data, dict):
            payload = urllib.parse.urlencode(data).encode()
            hdrs.setdefault("Content-Type", "application/x-www-form-urlencoded")
        req = urllib.request.Request(BASE + path, data=payload, headers=hdrs, method=method)
        try:
            with self.opener.open(req, timeout=timeout) as resp:
                return Response(resp.status, resp.headers, resp.read())
        except urllib.error.HTTPError as exc:
            return Response(exc.code, exc.headers, exc.read())

    def get(self, path: str, **kwargs) -> Response:
        return self.request("GET", path, **kwargs)

    def post(self, path: str, data=None, **kwargs) -> Response:
        return self.request("POST", path, data=data, **kwargs)

    def cookie(self, name: str):
        for cookie in self.jar:
            if cookie.name == name:
                return cookie
        return None


def nonce_from(html: str) -> str | None:
    for pattern in (
        r'name="nonce"[^>]*value="([^"]+)"',
        r'value="([^"]+)"[^>]*name="nonce"',
    ):
        match = re.search(pattern, html)
        if match:
            return match.group(1)
    return None


def csrf_from(html: str) -> str | None:
    match = re.search(r"csrfNonce['\"]?\s*:\s*['\"]([0-9a-zA-Z]+)['\"]", html)
    return match.group(1) if match else None


def first_object(payload) -> dict | None:
    data = payload.get("data") if isinstance(payload, dict) else None
    if isinstance(data, dict):
        return data
    if isinstance(data, list) and data:
        return data[0]
    return None


def main() -> int:
    anon = Client()

    # ---------------------------------------------------------------- health
    health = anon.get("/healthz")
    check(
        "/healthz returns 200 OK",
        health.status == 200 and health.body.strip() == b"OK",
        f"status={health.status} body={health.body[:120]!r}",
    )
    check(
        "/healthz does not expose secrets or database details",
        not any(
            needle in health.body.lower()
            for needle in (b"mysql", b"password", b"database_url", b"secret")
        ),
        health.text[:200],
    )
    internal_health = anon.get("/healthcheck")
    check(
        "CTFd's built-in /healthcheck also answers 200",
        internal_health.status == 200,
        f"status={internal_health.status}",
    )

    # ------------------------------------------------------------------ root
    root = anon.get("/")
    setup_pending = root.status == 302 and "/setup" in root.header("Location")
    check(
        "CTFd is served at / (200, or a local redirect to /setup)",
        root.status == 200
        or (root.status == 302 and root.header("Location").startswith("/")),
        f"status={root.status} location={root.header('Location')}",
    )
    # Host-header allow-list: an unrelated Host must be rejected, not served.
    bad_host = anon.get("/", headers={"Host": "evil.example"})
    check(
        "an untrusted Host header is rejected",
        bad_host.status == 400,
        f"status={bad_host.status}",
    )
    render_host = anon.get("/", headers={"Host": "icsc-test.onrender.com"})
    check(
        "Render's public hostname is accepted (entrypoint auto-append)",
        render_host.status in (200, 302),
        f"status={render_host.status} location={render_host.header('Location')}",
    )

    admin = Client()
    if setup_pending:
        page = admin.get("/setup")
        check("/setup loads", page.status == 200, f"status={page.status}")
        nonce = nonce_from(page.text)
        check("setup form exposes a CSRF nonce", nonce is not None)
        created = admin.post(
            "/setup",
            {
                "ctf_name": "Standalone Render Integration CTF",
                "ctf_description": "standalone root-URL test",
                "user_mode": "users",
                "name": ADMIN_NAME,
                "email": ADMIN_EMAIL,
                "password": ADMIN_PASSWORD,
                "nonce": nonce or "",
            },
        )
        check(
            "CTFd setup completes and redirects to the root URL",
            created.status == 302 and created.header("Location").startswith("/"),
            f"status={created.status} location={created.header('Location')}",
        )
    else:
        login_page = admin.get("/login")
        nonce = nonce_from(login_page.text)
        logged_in = admin.post(
            "/login",
            {"name": ADMIN_NAME, "password": ADMIN_PASSWORD, "nonce": nonce or ""},
        )
        check(
            "admin login succeeds at /login",
            logged_in.status == 302 and logged_in.header("Location").startswith("/"),
            f"status={logged_in.status} location={logged_in.header('Location')}",
        )

    home = admin.get("/")
    check("CTFd homepage returns 200", home.status == 200, f"status={home.status}")

    not_mounted = anon.get("/ctf/")
    check(
        "CTFd is not mounted under /ctf/ after setup",
        not_mounted.status == 404,
        f"status={not_mounted.status} location={not_mounted.header('Location')}",
    )

    asset_urls = {
        url
        for url in re.findall(r'(?:src|href)="(/[^"]*)"', home.text)
        if not url.startswith("//")
    }
    outside = sorted(url for url in asset_urls if url.startswith("/ctf/"))
    check(
        "asset/link URLs are not prefixed with /ctf/",
        not outside,
        f"unexpected: {outside[:8]}",
    )
    css_urls = sorted(url for url in asset_urls if url.endswith(".css"))
    if check("CTFd page references a stylesheet", bool(css_urls), str(sorted(asset_urls)[:8])):
        css = anon.get(css_urls[0])
        check(
            "CTFd stylesheet loads from the root URL",
            css.status == 200 and "text/css" in css.header("Content-Type"),
            f"status={css.status} type={css.header('Content-Type')} url={css_urls[0]}",
        )

    session_cookie = admin.cookie("session")
    check(
        "CTFd session cookie is scoped to /",
        session_cookie is not None and session_cookie.path.rstrip("/") == "",
        f"path={getattr(session_cookie, 'path', None)}",
    )

    # ------------------------------------------------------------------- API
    admin_page = admin.get("/challenges")
    csrf = csrf_from(admin_page.text)
    check("admin challenges page exposes an API CSRF token", csrf is not None)

    api_headers = {
        "Content-Type": "application/json",
        "CSRF-Token": csrf or "",
        "Referer": BASE + "/challenges",
    }
    challenge = admin.post(
        "/api/v1/challenges",
        json.dumps(
            {
                "name": "Standalone Render Challenge",
                "category": "test",
                "description": "Solve me at the root URL.",
                "value": 100,
                "type": "standard",
                "state": "visible",
            }
        ).encode(),
        headers=api_headers,
    )
    challenge_id = None
    if challenge.status in (200, 201):
        created = first_object(challenge.json())
        challenge_id = created.get("id") if created else None
    check(
        "admin can create a challenge through /api/v1",
        challenge_id is not None,
        f"status={challenge.status} body={challenge.text[:300]}",
    )

    if challenge_id:
        flag = admin.post(
            "/api/v1/flags",
            json.dumps(
                {
                    "challenge_id": challenge_id,
                    "type": "static",
                    "content": FLAG,
                    "data": "",
                }
            ).encode(),
            headers=api_headers,
        )
        check(
            "admin can attach a flag",
            flag.status in (200, 201),
            f"status={flag.status} body={flag.text[:300]}",
        )

    boundary = "----render" + base64.b16encode(os.urandom(8)).decode()
    body = b"".join(
        [
            f"--{boundary}\r\n".encode(),
            b'Content-Disposition: form-data; name="nonce"\r\n\r\n',
            (csrf or "").encode(),
            b"\r\n",
            f"--{boundary}\r\n".encode(),
            b'Content-Disposition: form-data; name="file"; filename="notes.txt"\r\n',
            b"Content-Type: text/plain\r\n\r\n",
            ATTACHMENT,
            f"\r\n--{boundary}--\r\n".encode(),
        ]
    )
    upload = admin.post(
        "/api/v1/files",
        body,
        headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "CSRF-Token": csrf or "",
            "Referer": BASE + "/challenges",
        },
    )
    file_id = None
    file_location = None
    if upload.status in (200, 201):
        created_file = first_object(upload.json())
        if created_file:
            file_id = created_file.get("id")
            file_location = created_file.get("location")
    check(
        "admin can upload an attachment to the ephemeral upload folder",
        file_id is not None,
        f"status={upload.status} body={upload.text[:300]}",
    )

    # ---------------------------------------------------------------- player
    player = Client()
    register_page = player.get("/register")
    check("/register loads", register_page.status == 200, f"status={register_page.status}")
    register_nonce = nonce_from(register_page.text)
    registration = player.post(
        "/register",
        {
            "name": PLAYER_NAME,
            "email": PLAYER_EMAIL,
            "password": PLAYER_PASSWORD,
            "nonce": register_nonce or "",
        },
    )
    check(
        "a player can register at /register",
        registration.status == 302 and registration.header("Location").startswith("/"),
        f"status={registration.status} location={registration.header('Location')}",
    )

    if registration.status != 302:
        login_page = player.get("/login")
        login_nonce = nonce_from(login_page.text)
        player.post(
            "/login",
            {"name": PLAYER_NAME, "password": PLAYER_PASSWORD, "nonce": login_nonce or ""},
        )

    listing = player.get("/challenges")
    listing_api = player.get("/api/v1/challenges")
    check(
        "a player sees the challenge in the listing and API",
        listing.status == 200 and "Standalone Render Challenge" in listing_api.text,
        f"page={listing.status} api={listing_api.status}",
    )
    detail = player.get(f"/api/v1/challenges/{challenge_id}") if challenge_id else None
    check(
        "a player can fetch the challenge detail through /api/v1",
        detail is not None and detail.status == 200,
        f"status={getattr(detail, 'status', None)}",
    )

    player_csrf = csrf_from(player.get("/challenges").text) or ""
    player_headers = {
        "Content-Type": "application/json",
        "CSRF-Token": player_csrf,
        "Referer": BASE + "/challenges",
    }
    wrong = player.post(
        "/api/v1/challenges/attempt",
        json.dumps({"challenge_id": challenge_id, "submission": "flag{nope}"}).encode(),
        headers=player_headers,
    )
    check(
        "an incorrect submission is rejected",
        wrong.status == 200 and wrong.json().get("data", {}).get("status") == "incorrect",
        f"status={wrong.status} body={wrong.text[:200]}",
    )
    correct = player.post(
        "/api/v1/challenges/attempt",
        json.dumps({"challenge_id": challenge_id, "submission": FLAG}).encode(),
        headers=player_headers,
    )
    check(
        "the correct flag is accepted (submission + scoring)",
        correct.status == 200 and correct.json().get("data", {}).get("status") == "correct",
        f"status={correct.status} body={correct.text[:300]}",
    )

    if file_location:
        download_url = "/files/" + urllib.parse.quote(file_location, safe="/")
        download = player.get(download_url)
        check(
            "a player can download the attachment byte-for-byte",
            download.status == 200 and download.body == ATTACHMENT,
            f"status={download.status} sha1={hashlib.sha1(download.body).hexdigest()[:12]}",
        )

    scoreboard = player.get("/scoreboard")
    check(
        "the scoreboard page loads and shows the solver",
        scoreboard.status == 200 and PLAYER_NAME in scoreboard.text,
        f"status={scoreboard.status}",
    )
    board_api = player.get("/api/v1/scoreboard")
    check(
        "the scoreboard API returns the solver",
        board_api.status == 200 and PLAYER_NAME in board_api.text,
        f"status={board_api.status}",
    )

    traversal = anon.get("/..%2f..%2f..%2fetc%2fpasswd")
    check(
        "path traversal is rejected",
        traversal.status in (400, 403, 404) and b"root:" not in traversal.body,
        f"status={traversal.status}",
    )

    state = {
        "challenge_id": challenge_id,
        "file_id": file_id,
        "file_location": file_location,
        "attachment_sha1": hashlib.sha1(ATTACHMENT).hexdigest(),
        "player_name": PLAYER_NAME,
    }
    os.makedirs(os.path.dirname(STATE_PATH) or ".", exist_ok=True)
    with open(STATE_PATH, "w", encoding="utf-8") as handle:
        json.dump(state, handle, indent=2)

    failed = [name for name, ok, _ in RESULTS if not ok]
    print()
    print(f"{len(RESULTS) - len(failed)}/{len(RESULTS)} checks passed")
    if failed:
        print("failed checks:")
        for name in failed:
            print(f"  - {name}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
