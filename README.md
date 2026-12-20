# WordFlow

[![CI](https://github.com/panagi-e/wordflow/actions/workflows/ci.yml/badge.svg)](https://github.com/panagi-e/wordflow/actions/workflows/ci.yml)
![Platform: macOS 14.4+](https://img.shields.io/badge/platform-macOS%2014.4%2B-blue)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-required-black)
![Swift 6 toolchain](https://img.shields.io/badge/Swift-6-orange)
![Python 3.11](https://img.shields.io/badge/Python-3.11-3776ab)
[![Latest release](https://img.shields.io/github/v/release/panagi-e/wordflow)](https://github.com/panagi-e/wordflow/releases/latest)
![100% local](https://img.shields.io/badge/runtime-100%25%20local-brightgreen)
[![License: GPL v3](https://img.shields.io/github/license/panagi-e/wordflow)](LICENSE)

A fully local, Wispr Flow-style dictation utility for macOS. Hold Right Option,
speak, release, and cleaned English text appears at the cursor of whatever app
you are in, in under two seconds. Nothing leaves the machine. WordFlow is the
sibling of Polenta Meeting Notes: same architecture, same British-English
conventions, same privacy posture.

- **Primary model:** Parakeet TDT 0.6B v2 via MLX. **Alternative:** Whisper
  large-v3-turbo, one click away.
- **Deterministic cleanup only** (no LLM in v1): filler strip, personal
  dictionary, British spelling, em-dash removal, in a pluggable pipeline built
  to take a future LLM stage.
- **Menu bar app, no Dock icon**, with a floating pill while you dictate.
- **Fully offline after a one-time setup download.** Drag-install from a .dmg;
  nothing else installed by hand.

See `PRD.md`, `ACCEPTANCE.md`, and `DESIGN.md` for the full specification and the
decisions the build is pinned to.

## Layout

```
app/        the SwiftUI menu bar app (WordFlowApp) and its pure logic (WordFlowCore)
backend/    the Python FastAPI backend (wordflow), on 127.0.0.1:8770
fixtures/   the reference script, synthetic cleanup cases, and the user's voice recordings
scripts/    build_app.sh, build_dmg.sh, make_signing_cert.sh
docs/       the manual hardware checklist
```

## Download

Get the latest **WordFlow.dmg** from the
[Releases page](https://github.com/panagi-e/wordflow/releases/latest)
(Apple Silicon, macOS 14.4 or later). Each release lists its SHA-256 and the
install steps. The app is ad-hoc signed, not notarised: open it the first time
with right-click → **Open**, or on macOS 15 and later via **System Settings →
Privacy & Security → Open Anyway**. See [CHANGELOG.md](CHANGELOG.md) for what
changed.

## Installing (double-click app, no terminal)

To build it yourself instead (needs full Xcode 16 or later, not just the
Command Line Tools: the app's SwiftUI macros do not build without it),

```sh
make dmg
```

builds `dist/WordFlow.dmg`. Open it, drag **WordFlow.app** to Applications, then
right-click the app and choose **Open** once (it is signed locally, not
notarised). WordFlow lives in the menu bar — there is no Dock icon.

On first launch the app provisions its own Python backend into
`~/Library/Application Support/WordFlow/runtime` (from the bundled `uv`, no
system Python needed) and, if the speech models are not already in the Hugging
Face cache, downloads them once. After that it runs fully offline. Grant
**Microphone** and **Accessibility** when asked (Accessibility is what lets the
hotkey and text insertion work). Then hold **Right Option** (⌥, right of the space bar) and
speak; double-tap it to lock hands-free. Right Option is the default because
every Mac keyboard has it (MacBook built-in keyboards have no Right Control),
and, unlike a character key such as §, a modifier keeps working even while
another app has macOS secure input on. Pressing another key while holding it
(⌥3 for #, say) counts as a shortcut and cancels the dictation. Right Control,
Right Command, fn, § and F5 are selectable in Settings; a key you already chose
is kept.

`make dmg` signs with a local `*Local Signing` identity if it finds one, and
ad-hoc otherwise (no certificate needed; `SIGNING_IDENTITY=-` forces ad-hoc).
For permissions that survive rebuilds without re-prompting, create a stable
local identity once with `scripts/make_signing_cert.sh`.

## Developing

The backend runs under uv; the app is a SwiftPM package.

```sh
make gate        # the fast gate: backend pytest + Swift Testing (the meaning of green)
make pipeline    # slow tier: the real MLX models against the voice fixtures (reference machine)
make run         # run from the checkout (needs: cd backend && uv sync --extra models)
make dmg         # build and package the installable app
```

Building the app needs full Xcode 16 or later selected
(`sudo xcode-select -s /Applications/Xcode.app`); the backend tests need only uv.

`make run` points the app at the repo's backend via
`WORDFLOW_BACKEND_PYTHON` / `WORDFLOW_BACKEND_DIR`, so it skips provisioning. The
installed app needs none of this: on first run it provisions its own Python
backend into `~/Library/Application Support/WordFlow/runtime` from the bundled uv
binary, and downloads the models once. All user data (history, dictionary,
config, logs) lives in `~/Library/Application Support/WordFlow/data`; copy that
folder to carry your history and dictionary to another Mac.

## Using WordFlow from other local tools

The backend on `127.0.0.1:8770` is usable by other programs on your Mac (for
example a CLI that hands recorded audio to `/transcribe`). It is protected so
that web pages you visit cannot reach it:

- Every endpoint except `GET /health` needs the header `X-WordFlow-Token`. The
  token is in `~/Library/Application Support/WordFlow/data/api_token` (the
  `data_path` from `config.json`), created by the backend on first start with
  file mode 0600, so only your user account can read it. It stays the same
  across restarts; delete the file and restart WordFlow to rotate it.
- The `Host` header must be `127.0.0.1:8770` or `localhost:8770`, and requests
  carrying an `Origin` header (which browsers add) are refused with 403.

`/transcribe` takes a base64-encoded 16-bit mono WAV and returns the raw and
cleaned text (it is also recorded in History):

```sh
TOKEN=$(cat "$HOME/Library/Application Support/WordFlow/data/api_token")
AUDIO=$(base64 -i recording.wav | tr -d '\n')
curl -s http://127.0.0.1:8770/transcribe \
  -H "X-WordFlow-Token: $TOKEN" -H "Content-Type: application/json" \
  -d "{\"audio_base64\": \"$AUDIO\", \"sample_rate\": 16000, \"target_app\": \"my-tool\"}"
# {"dictation_id": 42, "raw": "...", "text": "...", "nothing_heard": false, "flags": []}
```

Request fields: `audio_base64` (required), `sample_rate` (default 16000),
`target_app` and `target_bundle_id` (optional labels shown in History), `locked`
(default false). For long recordings, write the JSON to a file and pass
`-d @request.json` instead.

## Releasing

CI (`.github/workflows/ci.yml`) runs `make gate` and `make dmg` on a macOS arm64
runner for every push and pull request, and uploads the DMG as a build artifact.
To publish a release, move the `Unreleased` notes in `CHANGELOG.md` under a
`## [x.y.z]` heading, then push a tag:

```sh
git tag v0.2.0 && git push origin v0.2.0
```

`.github/workflows/release.yml` builds the DMG with the version stamped from the
tag (`WORDFLOW_VERSION=0.2.0` sets `CFBundleShortVersionString` and
`CFBundleVersion` in the bundle; local builds keep the values in
`app/Support/Info.plist`) and attaches it, with its SHA-256, to a GitHub Release.

## Recording the voice fixtures

The latency and accuracy tests run against the user's own voice. Generate the
fixtures once:

```sh
uv run --with sounddevice --with numpy python backend/scripts/record_fixtures.py
```

## Coexistence with Polenta

WordFlow uses port 8770 and its own Application Support folder, distinct from
Polenta's 8765 and its vault, so both apps run at the same time.

## License

WordFlow is free software, released under the **GNU General Public License v3.0
or later** (see [LICENSE](LICENSE)). Copyright (C) 2026 Martin
([github.com/martfo](https://github.com/martfo)).

It bundles third-party language resources under their own terms: the
American-to-British map is derived from the VarCon dataset (see
`backend/wordflow/resources/NOTICE-VarCon.txt`), and the en_GB spelling
dictionary is the SCOWL/Hunspell `en_GB` data (see
`backend/wordflow/resources/dict/`), both redistributable and compatible with
the GPL.
