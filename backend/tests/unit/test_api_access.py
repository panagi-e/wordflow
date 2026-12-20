"""Access control on the local HTTP API: a web page the user visits must not be
able to read or change WordFlow data (CSRF, DNS rebinding), while local tools
holding the 0600 token file still can."""

import os
import stat

from wordflow.api.security import TOKEN_HEADER, ensure_api_token
from wordflow.history import store as history


def _seed(conn):
    history.create_dictation(conn, model="parakeet", raw_text="secret note",
                             cleaned_text="Secret note.")


def test_token_file_is_created_0600_with_enough_entropy(tmp_path):
    path = tmp_path / "data" / "api_token"
    token = ensure_api_token(path)
    assert len(bytes.fromhex(token)) >= 32
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    # Stable across restarts.
    assert ensure_api_token(path) == token


def test_token_file_permissions_are_tightened(tmp_path):
    path = tmp_path / "api_token"
    path.write_text("abc123\n")
    os.chmod(path, 0o644)
    assert ensure_api_token(path) == "abc123"
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600


def test_stale_tmp_file_is_replaced_not_reused(tmp_path):
    # A leftover api_token.tmp (from a crash, or planted as a symlink) is never
    # written through: the token lands in a fresh 0600 file.
    path = tmp_path / "api_token"
    outside = tmp_path / "outside.txt"
    outside.write_text("untouched\n")
    os.chmod(outside, 0o644)
    (tmp_path / "api_token.tmp").symlink_to(outside)
    token = ensure_api_token(path)
    assert outside.read_text() == "untouched\n"
    assert path.read_text().strip() == token
    assert not path.is_symlink()
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600

    stale = tmp_path / "api_token.tmp"
    path.unlink()
    stale.write_text("old")
    os.chmod(stale, 0o644)
    ensure_api_token(path)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600


def test_create_app_writes_token_file(state, data):
    from wordflow.api.app import create_app

    assert not data.api_token_path.exists()
    create_app(state)
    assert data.api_token_path.read_text().strip()


def test_health_needs_no_token(anon_client):
    response = anon_client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "ok"


def test_head_health_needs_no_token(anon_client):
    assert anon_client.head("/health").status_code == 200


def test_missing_token_is_rejected(anon_client, conn):
    _seed(conn)
    assert anon_client.get("/history").status_code == 401
    assert anon_client.post("/history/clear").status_code == 401
    assert len(history.list_dictations(conn)) == 1


def test_wrong_token_is_rejected(anon_client, conn):
    _seed(conn)
    response = anon_client.get("/history", headers={TOKEN_HEADER: "0" * 64})
    assert response.status_code == 403
    assert "Secret" not in response.text


def test_right_token_is_accepted(anon_client, api_token, conn):
    _seed(conn)
    response = anon_client.get("/history", headers={TOKEN_HEADER: api_token})
    assert response.status_code == 200
    assert response.json()[0]["cleaned_text"] == "Secret note."


def test_localhost_host_is_accepted(state, api_token, config):
    from fastapi.testclient import TestClient
    from wordflow.api.app import create_app

    c = TestClient(create_app(state), base_url=f"http://localhost:{config.backend_port}",
                   headers={TOKEN_HEADER: api_token})
    assert c.get("/history").status_code == 200


def test_rebinding_host_is_rejected_even_with_token(client, conn):
    # The probe from the review: GET /history with Host: evil.example returned data.
    _seed(conn)
    response = client.get("/history", headers={"Host": "evil.example"})
    assert response.status_code == 403
    assert "Secret" not in response.text
    assert client.get("/health", headers={"Host": "evil.example"}).status_code == 403


def test_host_with_wrong_port_is_rejected(client):
    assert client.get("/history", headers={"Host": "127.0.0.1:9999"}).status_code == 403


def test_cross_site_simple_post_cannot_clear_history(anon_client, conn):
    # The probe from the review: a page's form-style POST (text/plain, no
    # preflight) with an Origin header cleared history.
    _seed(conn)
    response = anon_client.post("/history/clear", content="x",
                                headers={"Origin": "https://evil.example",
                                         "Content-Type": "text/plain"})
    assert response.status_code in (401, 403)
    assert len(history.list_dictations(conn)) == 1


def test_origin_header_is_rejected_even_with_token(client, conn):
    _seed(conn)
    response = client.post("/history/clear", headers={"Origin": "https://evil.example"})
    assert response.status_code == 403
    assert len(history.list_dictations(conn)) == 1
    assert client.get("/health", headers={"Origin": "null"}).status_code == 403
