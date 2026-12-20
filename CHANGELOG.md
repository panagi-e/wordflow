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

- _To be filled in._

## [0.1.0]

- First version: local menu bar dictation with Parakeet TDT via MLX (Whisper
  as an alternative), deterministic British-English cleanup, and a
  drag-to-install DMG.
