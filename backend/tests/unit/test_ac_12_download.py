"""Section 12: the onboarding model downloader. huggingface_hub is replaced by a
fake module so these run without the network or the models extra."""

from __future__ import annotations

import json
import sys
import types

import pytest

from wordflow import download as dl


class ConnectError(Exception):
    """Named like httpx's, which huggingface_hub 1.x raises when offline."""


@pytest.fixture
def config_path(tmp_path):
    path = tmp_path / "config.json"
    path.write_text(json.dumps({"data_path": str(tmp_path / "data")}))
    return str(path)


def _install_fake_hub(monkeypatch, snapshot_download):
    module = types.ModuleType("huggingface_hub")
    module.snapshot_download = snapshot_download
    monkeypatch.setitem(sys.modules, "huggingface_hub", module)


def _snapshot(tmp_path, repo: str) -> str:
    cache = tmp_path / "hub" / ("models--" + repo.replace("/", "--"))
    snap = cache / "snapshots" / "abc123"
    snap.mkdir(parents=True, exist_ok=True)
    (snap / "config.json").write_text("{}")
    (cache / "blobs").mkdir(exist_ok=True)
    return str(snap)


def test_ac_12_2_a_download_never_passes_resume_download(monkeypatch, tmp_path, config_path):
    # huggingface_hub 2.x rejects resume_download; resuming is the default.
    calls = []

    def snapshot_download(*, repo_id, **kwargs):
        calls.append(kwargs)
        if "resume_download" in kwargs:
            raise TypeError("snapshot_download() got an unexpected keyword argument 'resume_download'")
        return _snapshot(tmp_path, repo_id)

    _install_fake_hub(monkeypatch, snapshot_download)
    revisions = dl.download(config_path)
    assert set(revisions) == {"parakeet", "whisper"}
    assert all("resume_download" not in c for c in calls)


def test_ac_12_2_b_offline_gives_a_plain_message_not_a_traceback(monkeypatch, config_path, capsys):
    def snapshot_download(*, repo_id, local_files_only=False, **kwargs):
        if local_files_only:
            raise FileNotFoundError("not cached")
        raise ConnectError("[Errno 8] nodename nor servname provided")

    _install_fake_hub(monkeypatch, snapshot_download)
    assert dl.main(["download", config_path]) == 1
    err = capsys.readouterr().err.strip().splitlines()
    assert err[-1].startswith("Could not reach Hugging Face")
    assert "Traceback" not in "\n".join(err)


def test_ac_12_2_c_offline_with_complete_cache_succeeds(monkeypatch, tmp_path, config_path):
    def snapshot_download(*, repo_id, local_files_only=False, **kwargs):
        if local_files_only:
            return _snapshot(tmp_path, repo_id)
        raise ConnectError("offline")

    _install_fake_hub(monkeypatch, snapshot_download)
    assert dl.main(["download", config_path]) == 0


def test_ac_12_2_d_offline_with_partial_cache_fails(monkeypatch, tmp_path, config_path, capsys):
    def snapshot_download(*, repo_id, local_files_only=False, **kwargs):
        if local_files_only:
            snap = _snapshot(tmp_path, repo_id)
            blobs = tmp_path / "hub" / ("models--" + repo_id.replace("/", "--")) / "blobs"
            (blobs / "deadbeef.incomplete").write_bytes(b"half")
            return snap
        raise ConnectError("offline")

    _install_fake_hub(monkeypatch, snapshot_download)
    assert dl.main(["download", config_path]) == 1
    assert "Could not reach Hugging Face" in capsys.readouterr().err


def test_ac_12_2_e_other_failures_are_one_line(monkeypatch, config_path, capsys):
    def snapshot_download(*, repo_id, local_files_only=False, **kwargs):
        if local_files_only:
            raise FileNotFoundError("not cached")
        raise RuntimeError("disk full")

    _install_fake_hub(monkeypatch, snapshot_download)
    assert dl.main(["download", config_path]) == 1
    err = capsys.readouterr().err.strip()
    assert "disk full" in err and "Traceback" not in err
