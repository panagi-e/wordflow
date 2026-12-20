"""Access control for the local HTTP API on 127.0.0.1.

Binding to loopback alone does not keep other software out: any web page the
user visits can fire requests at 127.0.0.1 (a "simple" POST needs no CORS
preflight), and a DNS-rebinding page can even read the answers. Three checks
close that:

* every request must name the loopback address in its Host header
  (127.0.0.1:<port> or localhost:<port>), which defeats DNS rebinding;
* any request carrying an Origin header is refused, since browsers send one on
  cross-site requests and legitimate local clients (the app, curl, scripts) do
  not;
* every endpoint except GET /health needs the shared secret from the
  `api_token` file in the data folder, sent as the X-WordFlow-Token header.

The token file is created at backend startup with mode 0600, so any process
running as the same user can read it and call the API; that is the intended
way for other local tools to use WordFlow.
"""

from __future__ import annotations

import hmac
import os
import secrets
from pathlib import Path

from starlette.types import ASGIApp, Receive, Scope, Send

TOKEN_HEADER = "X-WordFlow-Token"
TOKEN_FILENAME = "api_token"
OPEN_PATHS = {("GET", "/health"), ("HEAD", "/health")}


def ensure_api_token(path: Path) -> str:
    """Return the token stored at `path`, creating it (0600) when missing or
    empty. An existing token is kept so running clients stay authorised across
    backend restarts."""
    path = Path(path)
    try:
        existing = path.read_text().strip()
    except FileNotFoundError:
        existing = ""
    if existing:
        if (path.stat().st_mode & 0o777) != 0o600:
            os.chmod(path, 0o600)
        return existing
    path.parent.mkdir(parents=True, exist_ok=True)
    token = secrets.token_hex(32)
    tmp = path.with_name(path.name + ".tmp")
    # A stale tmp file (from a crash) could carry a looser mode, or be a symlink
    # planted elsewhere; remove it and create a fresh file exclusively, so the
    # token is only ever written to a new 0600 file.
    tmp.unlink(missing_ok=True)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(tmp, flags, 0o600)
    try:
        os.fchmod(fd, 0o600)  # the umask cannot loosen it, but be explicit
        os.write(fd, (token + "\n").encode("ascii"))
    finally:
        os.close(fd)
    os.replace(tmp, path)
    return token


def allowed_hosts(port: int) -> set[str]:
    return {f"127.0.0.1:{port}", f"localhost:{port}"}


class LocalAccessMiddleware:
    """Pure ASGI middleware enforcing the Host, Origin and token checks."""

    def __init__(self, app: ASGIApp, *, token: str, port: int):
        self.app = app
        self.token = token.encode("utf-8")
        self.hosts = allowed_hosts(port)

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        headers: dict[bytes, list[bytes]] = {}
        for name, value in scope.get("headers", []):
            headers.setdefault(name.lower(), []).append(value)

        status, detail = self._check(scope, headers)
        if status:
            await _deny(send, status, detail)
            return
        await self.app(scope, receive, send)

    def _check(self, scope: Scope, headers: dict[bytes, list[bytes]]) -> tuple[int, str]:
        hosts = headers.get(b"host", [])
        if len(hosts) != 1 or hosts[0].decode("latin-1").lower() not in self.hosts:
            return 403, "forbidden host"
        if b"origin" in headers:
            return 403, "cross-origin requests are not allowed"
        if (scope.get("method", "GET"), scope.get("path", "")) in OPEN_PATHS:
            return 0, ""
        tokens = headers.get(TOKEN_HEADER.lower().encode("ascii"), [])
        if len(tokens) != 1:
            return 401, f"missing {TOKEN_HEADER} header"
        if not hmac.compare_digest(tokens[0].strip(), self.token):
            return 403, f"wrong {TOKEN_HEADER}"
        return 0, ""


async def _deny(send: Send, status: int, detail: str) -> None:
    import json

    body = json.dumps({"detail": detail}).encode("utf-8")
    await send({
        "type": "http.response.start",
        "status": status,
        "headers": [
            (b"content-type", b"application/json"),
            (b"content-length", str(len(body)).encode("ascii")),
        ],
    })
    await send({"type": "http.response.body", "body": body})
