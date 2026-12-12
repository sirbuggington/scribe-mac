#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[[ "$(uname -m)" == arm64 && "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ]] || { echo "Use an Apple Silicon Mac running macOS 15 or later."; exit 1; }
xcrun --find swift >/dev/null
command -v python3.13 >/dev/null || { echo "Install Python 3.13 with brew install python@3.13"; exit 1; }
target="$HOME/Applications/Scribe.app"
if [[ -e "$target" || -e /Applications/Scribe.app ]]; then
  echo "Scribe is already installed. This first-install script leaves it untouched."
  exit 1
fi
ALLOW_ADHOC_SIGN=1 ./scripts/build-app.sh
data="$HOME/Library/Application Support/Cadence"
venv="$data/stt-venv"
if [[ ! -e "$venv" ]]; then python3.13 -m venv "$venv"; fi
py="$venv/bin/python"
"$py" -m pip install --upgrade pip
"$py" -m pip install -r scripts/requirements-stt.txt
export HF_HOME="$data/models/hf"
export HF_HUB_CACHE="$HF_HOME/hub"
"$py" - <<'PY'
from huggingface_hub import snapshot_download
from pathlib import Path
for name in ("cohere-transcribe-2.0-8bit", "cohere-transcribe-2.0-nano-bf16"):
    folder = Path(snapshot_download("mlx-community/" + name))
    if not (folder / "config.json").is_file() or not any(folder.glob("*.safetensors")):
        raise SystemExit(f"Incomplete model download: {name}")
PY
mkdir -p "$HOME/Applications"
ditto dist/Scribe.app "$target"
codesign --verify --deep --strict "$target"
"$target/Contents/MacOS/cadencectl" status
open "$target"
