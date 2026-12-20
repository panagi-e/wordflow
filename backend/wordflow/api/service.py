"""The dictation service: audio in, cleaned text out, history written. Shared by
the /transcribe endpoint and the tests so both exercise the same path."""

from __future__ import annotations

import logging
from dataclasses import dataclass
from pathlib import Path

from wordflow.asr.audio import decode_wav_base64, looks_silent
from wordflow.asr.manager import ModelManager
from wordflow.cleanup.pipeline import CleanupResult, Pipeline
from wordflow.cleanup.stages import CleanupContext
from wordflow.config import Config
from wordflow.dictionary.store import read_entries
from wordflow.history import store as history
from wordflow.storage import settings as settings_store
from wordflow.storage.paths import DataFolder

log = logging.getLogger("wordflow")

# When keep-audio is on, retain audio for only the most recent few dictations,
# as a recovery safety net rather than an indefinite archive.
KEEP_AUDIO_LAST = 5


@dataclass
class DictationOutcome:
    dictation_id: int | None
    raw: str
    text: str
    nothing_heard: bool
    flags: list[str]
    # True when the model could not transcribe: the dictation is in History
    # marked 'failed' with its audio kept, ready to re-transcribe (AC-6.7).
    failed: bool = False
    error: str | None = None


def _read_fillers(data: DataFolder) -> list[str]:
    if not data.fillers_path.exists():
        return []
    out = []
    for line in data.fillers_path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            out.append(line)
    return out


def build_context(data: DataFolder) -> CleanupContext:
    return CleanupContext(
        fillers=_read_fillers(data),
        dict_entries=read_entries(data.dictionary_path),
    )


def cleanup_toggles(conn, config: Config) -> dict[str, bool]:
    stored = settings_store.get(conn, "cleanup")
    if isinstance(stored, dict):
        return stored
    return config.cleanup.model_dump()


def run_dictation(
    *, conn, data: DataFolder, config: Config, manager: ModelManager, pipeline: Pipeline,
    audio_base64: str, sample_rate: int, target_app: str | None = None,
    target_bundle_id: str | None = None,
) -> DictationOutcome:
    samples, rate = decode_wav_base64(audio_base64)
    if rate != sample_rate:
        # The app promises 16 kHz; trust the WAV header, but note a mismatch.
        log.warning("declared sample rate %s but WAV says %s", sample_rate, rate)

    if looks_silent(samples, rate):
        return DictationOutcome(None, "", "", nothing_heard=True, flags=[])

    try:
        raw = manager.transcribe(samples, rate).strip()
    except Exception as exc:  # noqa: BLE001 - any engine failure must not lose the audio
        # The model failed (not loaded, out of memory, a crash in MLX). Keep the
        # audio whatever the keep-audio setting, and record a 'failed' history
        # row pointing at it, so the dictation can be re-transcribed later.
        log.exception("transcription failed; keeping the audio for re-transcription")
        audio_path = _persist_audio(data, audio_base64)
        dictation_id = history.create_dictation(
            conn, model=manager.active_model, raw_text="", cleaned_text="",
            target_app=target_app, target_bundle_id=target_bundle_id,
            audio_path=audio_path, status=history.STATUS_FAILED,
        )
        return DictationOutcome(
            dictation_id=dictation_id, raw="", text="", nothing_heard=False, flags=[],
            failed=True, error=f"{type(exc).__name__}: {exc}"[:300],
        )
    if not raw:
        # The model heard nothing recognisable (a cough, a stray noise).
        return DictationOutcome(None, "", "", nothing_heard=True, flags=[])

    try:
        result = pipeline.run(raw, build_context(data))
    except Exception:  # noqa: BLE001 - e.g. an unreadable dictionary file
        # Never lose a good transcript to a cleanup problem: record the raw text.
        log.exception("cleanup failed; using the raw transcript")
        result = CleanupResult(text=raw, raw=raw)
    keep_audio = bool(settings_store.get(conn, "keep_audio", config.keep_audio))
    audio_path = None
    if keep_audio:
        audio_path = _persist_audio(data, audio_base64)

    dictation_id = history.create_dictation(
        conn, model=manager.active_model, raw_text=raw, cleaned_text=result.text,
        target_app=target_app, target_bundle_id=target_bundle_id, audio_path=audio_path,
    )
    if audio_path:
        history.prune_kept_audio(conn, KEEP_AUDIO_LAST)
    return DictationOutcome(
        dictation_id=dictation_id, raw=raw, text=result.text,
        nothing_heard=False, flags=result.flags,
    )


class RetranscribeError(Exception):
    """The model could not re-transcribe kept audio. The history row and its
    audio are left exactly as they were, so the user can try again."""


def retranscribe(
    *, conn, data: DataFolder, config: Config, manager: ModelManager, pipeline: Pipeline,
    row: dict, model: str | None = None,
) -> DictationOutcome:
    """Re-run a kept dictation's audio, optionally on a different model (e.g.
    Whisper), update its history entry, and return the new text.

    Raises RetranscribeError when the model fails. When the model hears nothing,
    the row (and, for a failed dictation, its status and audio) is left as it
    was and the outcome reports nothing_heard."""
    from wordflow.asr.audio import decode_wav_file

    samples, rate = decode_wav_file(row["audio_path"])
    name = model or manager.active_model
    try:
        raw = manager.transcribe_on(name, samples, rate).strip()
    except Exception as exc:  # noqa: BLE001 - reported to the caller; audio kept
        log.exception("re-transcription failed; keeping the audio")
        raise RetranscribeError(f"{type(exc).__name__}: {exc}"[:300]) from exc
    if not raw:
        return DictationOutcome(
            dictation_id=row["id"], raw="", text="", nothing_heard=True, flags=[],
            failed=row.get("status") == history.STATUS_FAILED,
        )
    try:
        result = pipeline.run(raw, build_context(data))
    except Exception:  # noqa: BLE001 - same fallback as run_dictation
        log.exception("cleanup failed; using the raw transcript")
        result = CleanupResult(text=raw, raw=raw)
    conn.execute(
        "UPDATE dictations SET raw_text = ?, cleaned_text = ?, char_count = ?, model = ?, "
        "status = ? WHERE id = ?",
        (raw, result.text, len(result.text), name, history.STATUS_OK, row["id"]),
    )
    conn.commit()
    if row.get("status") == history.STATUS_FAILED:
        # The audio was kept only because the first attempt failed. Now that the
        # text is safe, drop it unless the user opted in to keeping audio.
        if not bool(settings_store.get(conn, "keep_audio", config.keep_audio)):
            Path(row["audio_path"]).unlink(missing_ok=True)
            conn.execute("UPDATE dictations SET audio_path = NULL WHERE id = ?", (row["id"],))
            conn.commit()
        else:
            history.prune_kept_audio(conn, KEEP_AUDIO_LAST)
    return DictationOutcome(
        dictation_id=row["id"], raw=raw, text=result.text,
        nothing_heard=False, flags=result.flags,
    )


def _persist_audio(data: DataFolder, audio_base64: str) -> str:
    import base64
    import uuid

    data.audio_dir.mkdir(parents=True, exist_ok=True)
    from wordflow.storage.db import utcnow

    # The timestamp has one-second resolution, so a random suffix keeps two
    # dictations in the same second (e.g. two quick failures) from colliding.
    path = data.audio_dir / f"{utcnow().replace(':', '-')}-{uuid.uuid4().hex[:8]}.wav"
    path.write_bytes(base64.b64decode(audio_base64))
    return str(path)
