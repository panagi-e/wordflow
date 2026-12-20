"""Section 6: history storage, search, retention, and audio deletion."""

from datetime import datetime, timedelta, timezone
from pathlib import Path

from wordflow.history import retention
from wordflow.history import store as history
from wordflow.storage.db import utcnow


def test_ac_6_1_a_records_all_fields(conn):
    did = history.create_dictation(
        conn, model="parakeet", raw_text="raw text", cleaned_text="clean text",
        target_app="Notes", target_bundle_id="com.apple.Notes", inserted=True)
    row = history.get_dictation(conn, did)
    assert row["model"] == "parakeet"
    assert row["target_app"] == "Notes"
    assert row["inserted"] == 1
    assert row["created_at"]


def test_ac_6_1_c_keeps_raw_and_cleaned(conn):
    did = history.create_dictation(
        conn, model="parakeet", raw_text="the color center", cleaned_text="The colour centre")
    row = history.get_dictation(conn, did)
    assert row["raw_text"] == "the color center"
    assert row["cleaned_text"] == "The colour centre"


def test_ac_6_2_a_search(conn):
    history.create_dictation(conn, model="parakeet", raw_text="a", cleaned_text="the quarterly review")
    history.create_dictation(conn, model="parakeet", raw_text="b", cleaned_text="lunch plans")
    hits = history.list_dictations(conn, query="quarterly")
    assert len(hits) == 1
    assert "quarterly" in hits[0]["cleaned_text"]


def test_ac_6_3_a_retention_default_90_days(conn):
    old = (datetime.now(timezone.utc) - timedelta(days=100)).isoformat(timespec="seconds")
    recent = utcnow()
    history.create_dictation(conn, model="parakeet", raw_text="x", cleaned_text="old", created_at=old)
    history.create_dictation(conn, model="parakeet", raw_text="y", cleaned_text="new", created_at=recent)
    removed = retention.purge_old_entries(conn, days=90)
    assert len(removed) == 1
    remaining = [r["cleaned_text"] for r in history.list_dictations(conn)]
    assert remaining == ["new"]


def test_ac_6_4_a_no_audio_kept_by_default(conn, data):
    did = history.create_dictation(conn, model="parakeet", raw_text="x", cleaned_text="y")
    assert history.get_dictation(conn, did)["audio_path"] is None
    # The data folder has no audio files after a normal dictation.
    assert not data.audio_dir.exists() or not any(data.audio_dir.glob("*.wav"))


def test_ac_6_4_b_kept_audio_removed_with_entry(conn, data, tmp_path):
    audio = tmp_path / "clip.wav"
    audio.write_bytes(b"RIFFfake")
    did = history.create_dictation(
        conn, model="parakeet", raw_text="x", cleaned_text="y", audio_path=str(audio))
    assert audio.exists()
    history.delete_dictation(conn, did)
    assert not audio.exists()


def test_prune_kept_audio_keeps_only_last_n(conn, tmp_path):
    files = []
    for i in range(7):
        f = tmp_path / f"{i}.wav"
        f.write_bytes(b"RIFFfake")
        files.append(f)
        history.create_dictation(conn, model="parakeet", raw_text="x", cleaned_text="y",
                                 audio_path=str(f))
    pruned = history.prune_kept_audio(conn, keep=5)
    assert pruned == 2
    # The two oldest audio files are gone and their paths cleared; the newest 5 remain.
    kept = [r for r in history.list_dictations(conn) if r["audio_path"]]
    assert len(kept) == 5
    assert not files[0].exists() and not files[1].exists()
    assert files[6].exists()
    assert history.latest_with_audio(conn)["audio_path"] == str(files[6])


def test_retranscribe_last_recovers_from_kept_audio(client):
    """The recovery path: keep audio on, then re-run the last dictation's audio
    and get the (fake engine's) transcript back, updating the entry."""
    import numpy as np
    from tests.conftest import make_wav_base64

    client.put("/settings", json={"key": "keep_audio", "value": True})
    audio = make_wav_base64(np.random.default_rng(0).uniform(-0.3, 0.3, 16_000).astype(np.float32))
    did = client.post("/transcribe", json={"audio_base64": audio}).json()["dictation_id"]

    body = client.post("/history/retranscribe-last", json={}).json()
    assert body["dictation_id"] == did
    assert body["text"] == "Hello world"

    # With keep-audio off there is nothing to recover.
    fresh = client.post("/history/999/retranscribe", json={})
    assert fresh.status_code == 404


def test_ac_6_5_a_delete_and_clear(conn):
    a = history.create_dictation(conn, model="parakeet", raw_text="1", cleaned_text="one")
    history.create_dictation(conn, model="parakeet", raw_text="2", cleaned_text="two")
    history.delete_dictation(conn, a)
    assert len(history.list_dictations(conn)) == 1
    cleared = history.clear_all(conn)
    assert cleared == 1
    assert history.list_dictations(conn) == []


def test_ac_6_7_a_failed_transcription_is_kept_in_history(client, fake_engine, speech, data, conn):
    """When the model fails, the dictation is not lost: the response says so,
    History holds a 'failed' row, and its audio is kept even with keep-audio
    off, so it can be re-transcribed once the model works again."""
    def boom(samples, rate):
        raise RuntimeError("model crashed")

    working = fake_engine.transcribe
    fake_engine.transcribe = boom
    body = client.post("/transcribe", json={"audio_base64": speech, "target_app": "Notes"}).json()
    assert body["failed"] is True
    assert body["nothing_heard"] is False
    assert "model crashed" in body["error"]
    did = body["dictation_id"]
    assert did is not None

    row = history.get_dictation(conn, did)
    assert row["status"] == "failed"
    assert row["target_app"] == "Notes"
    assert row["audio_path"] and Path(row["audio_path"]).exists()
    listed = client.get("/history").json()
    assert listed[0]["id"] == did and listed[0]["status"] == "failed"

    # The model recovers: re-transcribing fills the row in and, because keep
    # audio is off, drops the audio that was kept only for the failure.
    fake_engine.transcribe = working
    again = client.post(f"/history/{did}/retranscribe", json={}).json()
    assert again["text"] == "Hello world"
    row = history.get_dictation(conn, did)
    assert row["status"] == "ok"
    assert row["cleaned_text"] == "Hello world"
    assert row["audio_path"] is None
    assert not data.audio_dir.exists() or not any(data.audio_dir.glob("*.wav"))


def test_ac_6_7_b_retranscribe_last_finds_a_failed_dictation(client, fake_engine, speech):
    def boom(samples, rate):
        raise RuntimeError("not loaded")

    working = fake_engine.transcribe
    fake_engine.transcribe = boom
    did = client.post("/transcribe", json={"audio_base64": speech}).json()["dictation_id"]
    fake_engine.transcribe = working
    body = client.post("/history/retranscribe-last", json={}).json()
    assert body["dictation_id"] == did
    assert body["text"] == "Hello world"


def test_ac_6_7_c_failed_audio_is_never_pruned(conn, tmp_path):
    failed_audio = tmp_path / "failed.wav"
    failed_audio.write_bytes(b"x")
    failed_id = history.create_dictation(
        conn, model="parakeet", raw_text="", cleaned_text="",
        audio_path=str(failed_audio), status="failed")
    for i in range(3):
        f = tmp_path / f"{i}.wav"
        f.write_bytes(b"x")
        history.create_dictation(conn, model="parakeet", raw_text="r", cleaned_text="c",
                                 audio_path=str(f))
    history.prune_kept_audio(conn, 1)
    assert failed_audio.exists()
    assert history.get_dictation(conn, failed_id)["audio_path"] == str(failed_audio)


def test_ac_6_7_d_successful_transcribe_reports_not_failed(client, speech):
    body = client.post("/transcribe", json={"audio_base64": speech}).json()
    assert body["failed"] is False and body["error"] is None
    assert body["dictation_id"] is not None


def _fail_once(client, fake_engine, speech) -> int:
    def boom(samples, rate):
        raise RuntimeError("not loaded")

    working = fake_engine.transcribe
    fake_engine.transcribe = boom
    try:
        return client.post("/transcribe", json={"audio_base64": speech}).json()["dictation_id"]
    finally:
        fake_engine.transcribe = working


def test_ac_6_7_d_retranscribe_model_failure_is_503_and_keeps_audio(client, fake_engine, speech, conn):
    did = _fail_once(client, fake_engine, speech)

    def boom(samples, rate):
        raise RuntimeError("still broken")

    fake_engine.transcribe = boom
    resp = client.post(f"/history/{did}/retranscribe", json={})
    assert resp.status_code == 503
    assert "still broken" in resp.json()["detail"]
    row = history.get_dictation(conn, did)
    assert row["status"] == "failed"
    assert row["audio_path"] and Path(row["audio_path"]).exists()


def test_ac_6_7_e_retranscribe_hearing_nothing_keeps_failed_row(client, fake_engine, speech, conn):
    did = _fail_once(client, fake_engine, speech)
    fake_engine.transcribe = lambda samples, rate: "  "
    body = client.post(f"/history/{did}/retranscribe", json={}).json()
    assert body["nothing_heard"] is True
    row = history.get_dictation(conn, did)
    assert row["status"] == "failed"
    assert row["audio_path"] and Path(row["audio_path"]).exists()


def test_ac_6_7_f_retranscribe_honours_config_keep_audio_default(client, fake_engine, speech, conn, config):
    # No keep_audio setting stored: the config default (on) applies, as it
    # does for a normal dictation, so the audio stays after recovery.
    config.keep_audio = True
    did = _fail_once(client, fake_engine, speech)
    client.post(f"/history/{did}/retranscribe", json={})
    row = history.get_dictation(conn, did)
    assert row["status"] == "ok"
    assert row["audio_path"] and Path(row["audio_path"]).exists()


def test_ac_6_7_g_two_failures_in_one_second_keep_both_audio_files(client, fake_engine, speech, conn):
    a = _fail_once(client, fake_engine, speech)
    b = _fail_once(client, fake_engine, speech)
    pa = history.get_dictation(conn, a)["audio_path"]
    pb = history.get_dictation(conn, b)["audio_path"]
    assert pa != pb
    assert Path(pa).exists() and Path(pb).exists()
