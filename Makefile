# One entry point for the fast gate. It runs the backend unit tests and the
# Swift Testing suite and is the single meaning of green.

.PHONY: gate gate-backend gate-app pipeline dmg app-bundle run

gate: gate-backend gate-app

# Run the app from the checkout against the repo's backend, for real dictation
# without building a signed bundle. Needs `cd backend && uv sync --extra models`
# once, and the models present in the Hugging Face cache. HF_HOME points at the
# default cache so the offline backend finds the already-downloaded weights.
run:
	cd app && \
	  WORDFLOW_BACKEND_PYTHON="$(CURDIR)/backend/.venv/bin/python3" \
	  WORDFLOW_BACKEND_DIR="$(CURDIR)/backend" \
	  HF_HOME="$(HOME)/.cache/huggingface" \
	  swift run WordFlowApp

gate-backend:
	cd backend && uv run pytest -q -m "not pipeline and not manual"

# When the active developer directory is the Command Line Tools, Testing.framework
# lives in a directory SwiftPM does not search by default. When full Xcode is
# selected (xcode-select -s, as on CI) the flags collapse to nothing: the CLT
# directory can exist alongside Xcode, and mixing its Testing.framework with
# Xcode's compiler would break the build. The app target itself (SwiftUI
# macros) needs full Xcode to build at all.
CLT_DIR := /Library/Developer/CommandLineTools
CLT_FRAMEWORKS := $(CLT_DIR)/Library/Developer/Frameworks
SWIFT_TEST_FLAGS := $(shell test "$$(xcode-select -p 2>/dev/null)" = "$(CLT_DIR)" && test -d $(CLT_FRAMEWORKS) && echo "-Xswiftc -F -Xswiftc $(CLT_FRAMEWORKS) -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays -Xlinker -F -Xlinker $(CLT_FRAMEWORKS) -Xlinker -rpath -Xlinker $(CLT_FRAMEWORKS)")

gate-app:
	cd app && swift test $(SWIFT_TEST_FLAGS)

# Slow tier: the real MLX speech models against the user's recorded fixtures, on
# the reference machine. Run at phase boundaries. Needs the models extra
# (uv sync --extra models) and the voice fixtures.
pipeline:
	cd backend && uv run pytest -q -m pipeline

app-bundle:
	bash scripts/build_app.sh

dmg: app-bundle
	bash scripts/build_dmg.sh
