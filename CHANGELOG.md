# Changelog

All notable changes to WordFlow are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). When releasing, rename the
`Unreleased` heading to `## [x.y.z] - YYYY-MM-DD` and push the matching `vx.y.z`
tag; the release workflow copies that section into the GitHub Release notes.

## Unreleased

## [0.2.0] - 2026-12-20

First release of this fork. The first launch after installing or updating needs
an internet connection, to set up the backend and (if missing) the speech models.

### Security

- The local backend API now requires a per-install token (`X-WordFlow-Token`,
  read from the 0600 `api_token` file in the data folder) on every endpoint but
  `/health`, and refuses requests with an `Origin` header or a non-localhost
  `Host`. A web page can no longer read or wipe your History. Local tools can
  still call `/transcribe`; see "Using WordFlow from other local tools" in the README.

### Changed

- The default hotkey is now **Right Option**, which every Mac keyboard has
  (MacBook keyboards have no Right Control). Anyone upgrading keeps Right Control;
  any saved choice is kept. Pressing another key while holding the hotkey cancels
  that dictation, so shortcuts like ⌥3 don't start one.
- First-run setup installs the exact pinned backend dependencies (`uv.lock`),
  so a fresh install can't pick up incompatible newer libraries.

### Added

- Build and release automation: CI on macOS arm64 (fast gate plus DMG), and a
  tag-driven release workflow that publishes the DMG with its SHA-256.
- Failed dictations are kept: the audio of a failed transcription is saved in
  History (marked failed, with a Re-transcribe button), and recordings made while
  the backend is unreachable are kept and sent when it comes back (or from the
  menu). Messages say "in History" only when that's true.

### Fixed

- Filler removal no longer changes meaning: "Do you know where the file is?"
  stays intact. Hesitations (um, uh, er, erm, hmm) are always removed; phrases
  like "you know" or "I mean" only when set off by commas.
- History search works (the query was escaped into the URL path).
- Dictionary entries containing spaces (or `/`, `+`) can be deleted.
- An interrupted first-run setup is detected and resumed on next launch;
  updating the app re-installs the bundled backend; model download no longer
  crashes on newer Hugging Face libraries and shows a plain message when offline.
- The build script no longer exits silently on Macs without a signing identity.
- Unsent recordings are resent only when the backend becomes ready, not on
  every health check; a recording the backend answers with an error is retried
  at most three times, then set aside. Transcription requests wait up to ten
  minutes, so a slow job is not saved and sent twice.
- A failed or empty dictation no longer hides the outcome (clipboard, secure
  input) of the dictation queued behind it.
- Re-transcribing from History or the menu reports a model failure or an empty
  result, and leaves the recording kept.
- Two recordings saved in the same second no longer overwrite each other.

## [0.1.0]

- First version: local menu bar dictation with Parakeet TDT via MLX (Whisper
  as an alternative), deterministic British-English cleanup, and a
  drag-to-install DMG.
