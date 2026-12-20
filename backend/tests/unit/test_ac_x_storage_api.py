"""The SQLite migration runner and the FastAPI surface end to end (with a fake
engine). Exercises the backend half of the core loop: transcribe -> cleanup ->
history, plus the dictionary, cleanup, and model endpoints."""

import numpy as np

from wordflow.storage.db import MIGRATIONS, open_db, schema_version
from tests.conftest import make_wav_base64


def test_migration_runner(tmp_path):
    conn = open_db(tmp_path / "index.sqlite")
    assert schema_version(conn) == len(MIGRATIONS)
    tables = {r[0] for r in conn.execute(
        "SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
    assert {"dictations", "dictionary_entries", "settings"} <= tables
    # Re-opening applies nothing new and does not error.
    conn.close()
    conn2 = open_db(tmp_path / "index.sqlite")
    assert schema_version(conn2) == len(MIGRATIONS)
    conn2.close()


def test_health(client):
    body = client.get("/health").json()
    assert body["status"] == "ok"
    assert body["active_model"] == "parakeet"


def test_ac_1_1_b_transcribe_end_to_end_writes_history(client, speech):
    response = client.post("/transcribe", json={"audio_base64": speech, "target_app": "Notes"})
    body = response.json()
    assert body["nothing_heard"] is False
    assert body["text"] == "Hello world"  # fake transcript, punctuation-capitalised
    assert body["raw"] == "hello world"
    # AC-4.6: it landed in history.
    history = client.get("/history").json()
    assert len(history) == 1
    assert history[0]["target_app"] == "Notes"
    assert history[0]["cleaned_text"] == "Hello world"


def test_ac_2_6_a_silence_through_api_writes_nothing(client, wav):
    silent = make_wav_base64(np.zeros(16_000, dtype=np.float32))
    body = client.post("/transcribe", json={"audio_base64": silent}).json()
    assert body["nothing_heard"] is True
    assert body["dictation_id"] is None
    assert client.get("/history").json() == []


def test_dictionary_endpoints(client):
    client.post("/dictionary", json={"canonical": "mieliepap", "hints": ["melly pap"]})
    entries = client.get("/dictionary").json()
    assert entries[0]["canonical"] == "mieliepap"
    assert entries[0]["hints"] == ["melly pap"]
    client.delete("/dictionary/mieliepap")
    assert client.get("/dictionary").json() == []


def test_cleanup_toggle_endpoint_persists(client):
    client.put("/cleanup", json={"toggles": {"british": False}})
    assert client.get("/cleanup").json()["british"] is False


def test_ac_5_2_correct_offers_dictionary_entry(client, speech):
    did = client.post("/transcribe", json={"audio_base64": speech}).json()["dictation_id"]
    # "hello world" -> "hello mieliepap": a single word change offers an entry.
    body = client.post(f"/history/{did}/correct", json={"text": "Hello mieliepap"}).json()
    assert body["offer"] == {"heard": "world", "corrected": "mieliepap"}


def test_model_switch_validates(client):
    assert client.post("/model", json={"name": "whisper"}).status_code == 200
    assert client.post("/model", json={"name": "nonsense"}).status_code == 422


def test_dictionary_entry_with_space_can_be_deleted(client):
    client.post("/dictionary", json={"canonical": "New York", "hints": ["new york"]})
    client.post("/dictionary", json={"canonical": "Claude Code", "hints": []})
    # What a correct client sends: the space percent-encoded once.
    assert client.delete("/dictionary/New%20York").json() == {"deleted": True}
    # The query form, for any spelling.
    assert client.delete("/dictionary", params={"canonical": "Claude Code"}).json() == {"deleted": True}
    assert client.get("/dictionary").json() == []


def test_dictionary_entry_with_slash_and_plus_can_be_deleted(client):
    client.post("/dictionary", json={"canonical": "TCP/IP", "hints": []})
    client.post("/dictionary", json={"canonical": "C++", "hints": []})
    assert client.delete("/dictionary/TCP%2FIP").json() == {"deleted": True}
    assert client.delete("/dictionary/C%2B%2B").json() == {"deleted": True}
    assert client.get("/dictionary").json() == []


def test_history_search_over_api(client, conn):
    from wordflow.history import store as history

    history.create_dictation(conn, model="parakeet", raw_text="hello world",
                             cleaned_text="Hello world.")
    history.create_dictation(conn, model="parakeet", raw_text="buy milk",
                             cleaned_text="Buy milk.")
    history.create_dictation(conn, model="parakeet", raw_text="100 percent",
                             cleaned_text="100% sure.")
    found = client.get("/history", params={"q": "hello world"}).json()
    assert [r["cleaned_text"] for r in found] == ["Hello world."]
    assert client.get("/history?q=hello%20world").json() == found
    assert [r["cleaned_text"] for r in client.get("/history", params={"q": "MILK"}).json()] == ["Buy milk."]
    # LIKE wildcards in the query are matched literally.
    assert [r["cleaned_text"] for r in client.get("/history", params={"q": "%"}).json()] == ["100% sure."]
    assert client.get("/history", params={"q": "_"}).json() == []
    assert len(client.get("/history").json()) == 3
