"""The onboarding model downloader: the only place the Hugging Face offline
flags are lifted, and only for the duration of the download (AC-10.2-b, AC-9.2).

Run as: python -m wordflow.download <path-to-config.json>

It fetches Parakeet and Whisper into the app's models folder (HF_HOME), records
the resolved commit revisions in models.lock.json so the backend loads pinned
revisions thereafter, and prints progress lines the app can show. After it
returns, normal operation runs fully offline.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

from wordflow.config import load_config
from wordflow.storage.paths import DataFolder

REPOS = {
    "parakeet": lambda c: c.models.parakeet,
    "whisper": lambda c: c.models.whisper,
}


def _lift_offline() -> None:
    # The one moment the guarantee is relaxed, on purpose. The cache stays at the
    # Hugging Face default, shared with the running backend.
    os.environ.pop("HF_HUB_OFFLINE", None)
    os.environ.pop("TRANSFORMERS_OFFLINE", None)


def _revision_from_snapshot(path: str) -> str | None:
    # huggingface_hub stores snapshots at .../snapshots/<commit>/...
    parts = Path(path).parts
    if "snapshots" in parts:
        i = parts.index("snapshots")
        if i + 1 < len(parts):
            return parts[i + 1]
    return None


class DownloadError(Exception):
    """A download failure with a message fit to show the user as is."""


def _looks_like_network_error(exc: BaseException) -> bool:
    """True for "could not reach the Hub" failures, whatever HTTP stack the
    installed huggingface_hub uses (requests in 0.x, httpx in 1.x+)."""
    names = {type(e).__name__ for e in _chain(exc)}
    network = {
        "ConnectionError", "ConnectError", "ConnectTimeout", "ReadTimeout", "Timeout",
        "TimeoutException", "NetworkError", "ProxyError", "SSLError", "NameResolutionError",
        "MaxRetryError", "NewConnectionError", "OfflineModeIsEnabled",
        "LocalEntryNotFoundError", "gaierror", "TimeoutError", "ConnectionRefusedError",
        "ConnectionResetError",
    }
    return bool(names & network)


def _chain(exc: BaseException):
    seen = set()
    while exc is not None and id(exc) not in seen:
        seen.add(id(exc))
        yield exc
        exc = exc.__cause__ or exc.__context__


def _load_record(path: Path) -> dict[str, str]:
    try:
        record = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return record if isinstance(record, dict) else {}


def _save_record(path: Path, record: dict[str, str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    os.replace(tmp, path)


def _complete_local_snapshot(snapshot_download, repo: str, recorded: str | None) -> str | None:
    """The cached snapshot for repo if an earlier run downloaded exactly that
    revision to completion (`recorded`, from the downloads record), else None.
    A snapshot directory alone proves nothing: an interrupted download leaves
    one behind with files missing. Lets a re-run of setup succeed offline when
    the models are already in the cache."""
    if not recorded:
        return None
    try:
        local = snapshot_download(repo_id=repo, local_files_only=True)
    except Exception:  # noqa: BLE001 - not cached, or cached incompletely
        return None
    snapshot = Path(local)
    if _revision_from_snapshot(local) != recorded:
        return None
    if not snapshot.is_dir() or not any(snapshot.iterdir()):
        return None
    repo_cache = snapshot.parent.parent  # .../models--org--name
    if any((repo_cache / "blobs").glob("*.incomplete")):
        return None
    return local


def _fetch(snapshot_download, repo: str, recorded: str | None = None) -> tuple[str, bool]:
    """Download repo; returns (local path, fetched online)."""
    # No resume_download argument: resuming is the default, and huggingface_hub
    # 2.x rejects the argument outright.
    try:
        return snapshot_download(repo_id=repo), True
    except Exception as exc:  # noqa: BLE001 - turned into a message below
        cached = _complete_local_snapshot(snapshot_download, repo, recorded)
        if cached is not None:
            print(f"Could not check {repo} online; using the copy already downloaded.", flush=True)
            return cached, False
        if _looks_like_network_error(exc):
            raise DownloadError(
                "Could not reach Hugging Face to download the speech models. "
                "Check the internet connection and press Try again; "
                "the download resumes where it stopped."
            ) from exc
        raise DownloadError(
            f"The speech model download failed ({type(exc).__name__}: {exc}). "
            "Press Try again; the download resumes where it stopped."
        ) from exc


def download(config_path: str) -> dict[str, str]:
    config = load_config(Path(config_path))
    _lift_offline()

    from huggingface_hub import snapshot_download

    record_path = DataFolder(config.data_path).downloads_record_path
    record = _load_record(record_path)
    revisions: dict[str, str] = {}
    for name, repo_of in REPOS.items():
        repo = repo_of(config)
        print(f"Downloading {name} ({repo})…", flush=True)
        local, online = _fetch(snapshot_download, repo, record.get(repo))
        revision = _revision_from_snapshot(local)
        if revision:
            revisions[name] = revision
            if online and record.get(repo) != revision:
                record[repo] = revision
                _save_record(record_path, record)
        print(f"Done {name}.", flush=True)

    print(f"Models ready: {', '.join(revisions) or 'none resolved'}", flush=True)
    return revisions


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: python -m wordflow.download <path-to-config.json>", file=sys.stderr)
        return 2
    try:
        download(argv[1])
    except DownloadError as exc:
        # One plain line, last on stderr: the app shows it as is.
        print(str(exc), file=sys.stderr, flush=True)
        return 1
    except Exception as exc:  # noqa: BLE001 - never a raw traceback to the user
        print(f"The speech model download failed ({type(exc).__name__}: {exc}).",
              file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
