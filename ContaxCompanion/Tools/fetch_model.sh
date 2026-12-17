#!/bin/bash
# Downloads the insights model once into ContaxCompanion/Models/<id> (git-ignored) so Release builds can
# ship it inside Contax Companion.app (Contents/Resources/Models/<id>). Resumable: re-run to continue.
# The model is Qwen2.5-7B-Instruct, 4-bit MLX conversion, Apache-2.0 (see ContaxCompanion/Resources/Acknowledgements.txt).
set -euo pipefail
MODEL_ID="mlx-community/Qwen2.5-7B-Instruct-4bit"
FILES=(config.json model.safetensors model.safetensors.index.json tokenizer.json tokenizer_config.json
       special_tokens_map.json added_tokens.json merges.txt vocab.json)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${ROOT}/Models/${MODEL_ID}"
mkdir -p "${DEST}"
for f in "${FILES[@]}"; do
  if [ -f "${DEST}/${f}" ]; then echo "have ${f}"; continue; fi
  echo "fetching ${f}"
  curl -fL --retry 5 -C - -o "${DEST}/${f}.part" "https://huggingface.co/${MODEL_ID}/resolve/main/${f}"
  mv "${DEST}/${f}.part" "${DEST}/${f}"
done
curl -fsSL -o "${DEST}/LICENSE" "https://huggingface.co/Qwen/Qwen2.5-7B-Instruct/resolve/main/LICENSE" || true
du -sh "${DEST}"
