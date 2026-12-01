#!/usr/bin/env python3
"""End-to-end integration test for the combined JupyterLab + CTFd Render image.

Talks to the running container over the *public* nginx port exactly as a
browser and Render's edge would, so it exercises the real routing, prefix
handling, cookies, static assets, uploads and WebSockets.

Standard library only: it is meant to run on a bare developer machine.

    BASE_URL=http://127.0.0.1:18080 \
    JUPYTER_TOKEN=... \
    STATE_PATH=tests/.artifacts/state.json \
    python tests/integration.py

Exit code 0 only when every check passed.
"""

from __future__ import annotations

import base64
import hashlib
import http.cookiejar
import json
import os
import re
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:18080").rstrip("/")
JUPYTER_TOKEN = os.environ["JUPYTER_TOKEN"]
ADMIN_NAME = "integration-admin"
ADMIN_EMAIL = "admin@example.test"
ADMIN_PASSWORD = os.environ.get("CTF_ADMIN_PASSWORD", "IntegrationAdmin!23")
PLAYER_NAME = "integration-player"
PLAYER_EMAIL = "player@example.test"
PLAYER_PASSWORD = "IntegrationPlayer!23"
FLAG = "flag{combined_gateway_ok}"
ATTACHMENT = b"attachment-payload-0123456789\n"
STATE_PATH = os.environ.get("STATE_PATH", "tests/.artifacts/state.json")

RESULTS: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail: str = "") -> bool:
    RESULTS.append((name, bool(ok), detail))
    line = ("PASS  " if ok else "FAIL  ") + name
    if detail and not ok:
        line += f"\n      -> {detail}"
    print(line, flush=True)
    return bool(ok)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Surface 3xx responses instead of following them."""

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
    # CTFd renders this with single quotes: 'csrfNonce': "<hex>"
    match = re.search(
        r"csrfNonce['\"]?\s*:\s*['\"]([0-9a-zA-Z]+)['\"]", html
    )
    return match.group(1) if match else None


def first_object(payload) -> dict | None:
    """CTFd API responses use either an object or a one-element list."""
    data = payload.get("data") if isinstance(payload, dict) else None
    if isinstance(data, dict):
        return data
    if isinstance(data, list) and data:
        return data[0]
    return None


def ws_status(path: str) -> str:
    """Perform a raw WebSocket handshake and return the HTTP status line."""
    parts = urllib.parse.urlsplit(BASE)
    key = base64.b64encode(os.urandom(16)).decode()
    request = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {parts.netloc}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        f"Origin: {BASE}\r\n\r\n"
    )
    with socket.create_connection((parts.hostname, parts.port or 80), timeout=20) as sock:
        sock.sendall(request.encode())
        data = sock.recv(4096)
    return data.decode("latin1").split("\r\n", 1)[0]


def main() -> int:
    anon = Client()

    # ---------------------------------------------------------------- Jupyter
    root = anon.get("/")
    check(
        "JupyterLab / responds (200, or a local redirect such as /lab)",
        root.status in (200, 302)
        and (root.status == 200 or root.header("Location").startswith("/")),
        f"status={root.status} location={root.header('Location')}",
    )

    login_page = anon.get("/login")
    check(
        "JupyterLab /login serves the login page (authentication enabled)",
        login_page.status == 200 and "password" in login_page.text.lower(),
        f"status={login_page.status} body={login_page.text[:200]}",
    )

    lab = anon.get("/lab")
    check(
        "JupyterLab /lab requires authentication",
        lab.status in (302, 403),
        f"status={lab.status} location={lab.header('Location')}",
    )

    bad = Client().get("/lab?token=definitely-wrong-token")
    check(
        "JupyterLab rejects an invalid token",
        bad.status in (403, 302),
        f"status={bad.status}",
    )

    jupyter = Client()
    login = jupyter.get("/lab?token=" + urllib.parse.quote(JUPYTER_TOKEN))
    check(
        "JupyterLab accepts the token and sets a session cookie",
        login.status in (200, 302) and jupyter.cookie("_xsrf") is not None,
        f"status={login.status} cookies={[c.name for c in jupyter.jar]}",
    )

    status = jupyter.get("/api/status")
    check(
        "JupyterLab API answers for an authenticated session",
        status.status == 200 and status.json().get("started") is not None,
        f"status={status.status} body={status.text[:200]}",
    )

    xsrf_cookie = jupyter.cookie("_xsrf")
    xsrf = urllib.parse.unquote(xsrf_cookie.value) if xsrf_cookie else ""
    api_headers = {
        "Authorization": f"token {JUPYTER_TOKEN}",
        "X-XSRFToken": xsrf,
        "Content-Type": "application/json",
        "Referer": BASE + "/lab",
    }

    kernel = jupyter.request("POST", "/api/kernels", data=b"{}", headers=api_headers)
    kernel_id = None
    if kernel.status in (200, 201):
        kernel_id = kernel.json().get("id")
    check(
        "JupyterLab starts a kernel",
        kernel_id is not None,
        f"status={kernel.status} body={kernel.text[:300]}",
    )

    if kernel_id:
        line = ws_status(
            f"/api/kernels/{kernel_id}/channels?token=" + urllib.parse.quote(JUPYTER_TOKEN)
        )
        check(
            "JupyterLab kernel WebSocket upgrades through nginx (101)",
            " 101 " in f" {line} ",
            line,
        )
        jupyter.request("DELETE", f"/api/kernels/{kernel_id}", headers=api_headers)

    # ------------------------------------------------------------------ CTFd
    redirect = anon.get("/ctf")
    check(
        "/ctf redirects to /ctf/",
        redirect.status == 301 and redirect.header("Location") == "/ctf/",
        f"status={redirect.status} location={redirect.header('Location')}",
    )

    admin = Client()
    entry = admin.get("/ctf/")
    setup_pending = entry.status == 302 and "/setup" in entry.header("Location")
    if setup_pending:
        check(
            "a fresh CTFd redirects to /ctf/setup (prefix preserved)",
            entry.header("Location").startswith("/ctf/"),
            entry.header("Location"),
        )
        page = admin.get("/ctf/setup")
        check("/ctf/setup loads", page.status == 200, f"status={page.status}")
        nonce = nonce_from(page.text)
        check("setup form exposes a CSRF nonce", nonce is not None)
        created = admin.post(
            "/ctf/setup",
            {
                "ctf_name": "Integration CTF",
                "ctf_description": "combined gateway test",
                "user_mode": "users",
                "name": ADMIN_NAME,
                "email": ADMIN_EMAIL,
                "password": ADMIN_PASSWORD,
                "nonce": nonce or "",
            },
        )
        check(
            "CTFd setup completes",
            created.status == 302 and created.header("Location").startswith("/ctf/"),
            f"status={created.status} location={created.header('Location')}",
        )
    else:
        check(
            "CTFd homepage loads under /ctf/",
            entry.status == 200,
            f"status={entry.status} location={entry.header('Location')}",
        )
        page = admin.get("/ctf/login")
        nonce = nonce_from(page.text)
        logged_in = admin.post(
            "/ctf/login",
            {"name": ADMIN_NAME, "password": ADMIN_PASSWORD, "nonce": nonce or ""},
        )
        check(
            "admin login succeeds",
            logged_in.status == 302 and "/ctf/" in logged_in.header("Location"),
            f"status={logged_in.status} location={logged_in.header('Location')}",
        )

    home = admin.get("/ctf/")
    check("CTFd homepage returns 200", home.status == 200, f"status={home.status}")

    # Every same-origin asset URL must stay under /ctf/. A missing prefix here
    # is exactly the failure mode that makes CTFd "load" but render unstyled.
    asset_urls = {
        url
        for url in re.findall(r'(?:src|href)="(/[^"]*)"', home.text)
        if not url.startswith("//")
    }
    outside = sorted(url for url in asset_urls if not url.startswith("/ctf/"))
    check(
        "every asset/link URL on the CTFd page is under /ctf/",
        not outside,
        f"escaped: {outside[:8]}",
    )

    css_urls = sorted(url for url in asset_urls if url.endswith(".css"))
    if check("CTFd page references a stylesheet", bool(css_urls), str(sorted(asset_urls)[:8])):
        css = anon.get(css_urls[0])
        check(
            "CTFd stylesheet loads with a CSS content type",
            css.status == 200 and "text/css" in css.header("Content-Type"),
            f"status={css.status} type={css.header('Content-Type')} url={css_urls[0]}",
        )

    js_urls = sorted(url for url in asset_urls if url.endswith(".js"))
    if check("CTFd page references a script", bool(js_urls)):
        js = anon.get(js_urls[0])
        check(
            "CTFd script loads",
            js.status == 200 and "javascript" in js.header("Content-Type"),
            f"status={js.status} type={js.header('Content-Type')} url={js_urls[0]}",
        )

    session_cookie = admin.cookie("session")
    check(
        "CTFd session cookie is scoped to /ctf",
        session_cookie is not None and session_cookie.path.rstrip("/") == "/ctf",
        f"path={getattr(session_cookie, 'path', None)}",
    )

    admin_page = admin.get("/ctf/challenges")
    csrf = csrf_from(admin_page.text)
    check("admin challenges page exposes an API CSRF token", csrf is not None)

    api_headers = {
        "Content-Type": "application/json",
        "CSRF-Token": csrf or "",
        "Referer": BASE + "/ctf/challenges",
    }
    challenge = admin.post(
        "/ctf/api/v1/challenges",
        json.dumps(
            {
                "name": "Integration Challenge",
                "category": "test",
                "description": "Solve me through the gateway.",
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
        "admin can create a challenge through /ctf/api",
        challenge_id is not None,
        f"status={challenge.status} body={challenge.text[:300]}",
    )

    if challenge_id:
        flag = admin.post(
            "/ctf/api/v1/flags",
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

    # Multipart upload through the proxied API. CTFd's CSRF middleware takes
    # the nonce from the form body for non-JSON POSTs, and the upload field is
    # named `file` (singular).
    boundary = "----icsc" + base64.b16encode(os.urandom(8)).decode()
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
        "/ctf/api/v1/files",
        body,
        headers={
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "CSRF-Token": csrf or "",
            "Referer": BASE + "/ctf/challenges",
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
        "admin can upload a challenge attachment",
        file_id is not None,
        f"status={upload.status} body={upload.text[:300]}",
    )

    # --------------------------------------------------------------- player
    player = Client()
    register_page = player.get("/ctf/register")
    register_nonce = nonce_from(register_page.text)
    registration = player.post(
        "/ctf/register",
        {
            "name": PLAYER_NAME,
            "email": PLAYER_EMAIL,
            "password": PLAYER_PASSWORD,
            "nonce": register_nonce or "",
        },
    )
    check(
        "a player can register",
        registration.status == 302 and registration.header("Location").startswith("/ctf/"),
        f"status={registration.status} location={registration.header('Location')}",
    )

    if registration.status != 302:
        login_page = player.get("/ctf/login")
        login_nonce = nonce_from(login_page.text)
        player.post(
            "/ctf/login",
            {"name": PLAYER_NAME, "password": PLAYER_PASSWORD, "nonce": login_nonce or ""},
        )

    # CTFd 3.8 renders the challenge list and detail in the browser; there is no
    # /challenges/<id> page route. Verify the listing and the detail API.
    listing = player.get("/ctf/challenges")
    listing_api = player.get("/ctf/api/v1/challenges")
    check(
        "a player sees the challenge in the listing",
        listing.status == 200 and "Integration Challenge" in listing_api.text,
        f"page={listing.status} api={listing_api.status}",
    )
    detail = player.get(f"/ctf/api/v1/challenges/{challenge_id}") if challenge_id else None
    check(
        "a player can fetch the challenge detail through /ctf/api",
        detail is not None and detail.status == 200,
        f"status={getattr(detail, 'status', None)}",
    )

    player_headers = {
        "Content-Type": "application/json",
        "CSRF-Token": csrf_from(player.get("/ctf/challenges").text) or "",
        "Referer": BASE + "/ctf/challenges",
    }

    wrong = player.post(
        "/ctf/api/v1/challenges/attempt",
        json.dumps({"challenge_id": challenge_id, "submission": "flag{nope}"}).encode(),
        headers=player_headers,
    )
    check(
        "an incorrect submission is rejected",
        wrong.status == 200 and wrong.json().get("data", {}).get("status") == "incorrect",
        f"status={wrong.status} body={wrong.text[:200]}",
    )

    correct = player.post(
        "/ctf/api/v1/challenges/attempt",
        json.dumps({"challenge_id": challenge_id, "submission": FLAG}).encode(),
        headers=player_headers,
    )
    check(
        "the correct flag is accepted (submission + scoring)",
        correct.status == 200 and correct.json().get("data", {}).get("status") == "correct",
        f"status={correct.status} body={correct.text[:300]}",
    )

    if file_location:
        download_url = "/ctf/files/" + urllib.parse.quote(file_location, safe="/")
        download = player.get(download_url)
        check(
            "a player can download the attachment byte-for-byte",
            download.status == 200 and download.body == ATTACHMENT,
            f"status={download.status} sha1={hashlib.sha1(download.body).hexdigest()[:12]}",
        )

    scoreboard = player.get("/ctf/scoreboard")
    check(
        "the scoreboard page loads and shows the solver",
        scoreboard.status == 200 and PLAYER_NAME in scoreboard.text,
        f"status={scoreboard.status}",
    )
    board_api = player.get("/ctf/api/v1/scoreboard")
    check(
        "the scoreboard API returns the solver",
        board_api.status == 200 and PLAYER_NAME in board_api.text,
        f"status={board_api.status}",
    )

    # -------------------------------------------------------------- security
    traversal = anon.get("/ctf/..%2f..%2f..%2fetc%2fpasswd")
    check(
        "path traversal is rejected",
        traversal.status in (400, 403, 404) and b"root:" not in traversal.body,
        f"status={traversal.status}",
    )
    internal = anon.get("/ctf/healthcheck")
    check(
        "CTFd's own /healthcheck is reachable through the prefix",
        internal.status == 200,
        f"status={internal.status}",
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
