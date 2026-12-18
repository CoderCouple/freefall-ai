#!/usr/bin/env bash
# Installs Kokoro-82M (local neural voice) for Freefall on Apple silicon, in its own folder.
# Freefall starts the server itself when it finds this install. Needs uv (brew install uv).
set -euo pipefail
K="$HOME/Library/Application Support/Freefall/kokoro"
mkdir -p "$K"
cd "$K"
[ -x .venv/bin/python ] || uv venv --python 3.12 -q .venv
PY=.venv/bin/python
# mlx-audio runs Kokoro on Apple's MLX. misaki does the English text→phonemes step; its
# [en] extra would pull in PyTorch, so install only what it actually imports.
uv pip install --python "$PY" -q "mlx-audio[server,tts]" misaki num2words spacy phonemizer-fork espeakng-loader
# misaki tries to download this spaCy model at runtime and fails inside a uv venv.
uv pip install --python "$PY" -q "en_core_web_sm @ https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl"
"$PY" -c "from misaki import en, espeak; en.G2P(trf=False, british=True, fallback=espeak.EspeakFallback(british=True))('ok'); print('Kokoro text pipeline ready')"
echo "Installed in $K. Restart Freefall; it starts the voice server on 127.0.0.1:8723."
