# Changelog

All notable changes to WordFlow are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/). When releasing, rename the
`Unreleased` heading to `## [x.y.z] - YYYY-MM-DD` and push the matching `vx.y.z`
tag; the release workflow copies that section into the GitHub Release notes.

## Unreleased

Planned as 0.2.0.

### Added

- Build and release automation: CI on macOS arm64 (fast gate plus DMG), and a
  tag-driven release workflow that publishes the DMG with its SHA-256.
- Version stamping from the release tag into the app bundle's Info.plist.

### Changed

- _To be filled in._

### Fixed

- Unsent recordings are resent only when the backend becomes ready, not on
  every health check; a recording the backend answers with an error is retried
  at most three times, then set aside. Transcription requests wait up to ten
  minutes, so a slow job is not saved and sent twice.
- Updating the app reinstalls the bundled backend even when its version number
  is unchanged.
- A failed or empty dictation no longer hides the outcome (clipboard, secure
  input) of the dictation queued behind it.
- Upgrading from a build that defaulted to Right Control keeps Right Control as
  the hotkey; fresh installs default to Right Option.
- Re-transcribing from History or the menu reports a model failure or an empty
  result, and leaves the recording kept.

## [0.1.0]

- First version: local menu bar dictation with Parakeet TDT via MLX (Whisper
  as an alternative), deterministic British-English cleanup, and a
  drag-to-install DMG.
