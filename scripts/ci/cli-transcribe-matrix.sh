#!/usr/bin/env bash
# Transcribes a reference clip with each downloaded model through the `petal` CLI.
# Usage: cli-transcribe-matrix.sh [--app <path>] [model-id ...]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP_PATH="$ROOT_DIR/.derived/build/Build/Products/Release/petal.app"
CLIP="$ROOT_DIR/assets/e2e/conversational_a.wav"
KEYWORDS=(ethiopia goat berries invigorated)

if [[ "${1:-}" == "--app" ]]; then
  APP_PATH="$2"
  shift 2
fi
PETAL="$APP_PATH/Contents/MacOS/petal"
[[ -x "$PETAL" ]] || { echo "Missing $PETAL. Build the app first." >&2; exit 2; }

if [[ $# -gt 0 ]]; then
  MODELS=("$@")
else
  MODELS=()
  while IFS= read -r id; do MODELS+=("$id"); done < <(
    "$PETAL" models --json | /usr/bin/python3 -c 'import json,sys; [print(m["id"]) for m in json.load(sys.stdin) if m["downloaded"]]'
  )
fi

failures=0
printf '%-32s %8s %8s  %s\n' MODEL SECONDS RTFx RESULT
for model in "${MODELS[@]}"; do
  start=$(/usr/bin/python3 -c 'import time; print(time.time())')
  if ! json=$("$PETAL" transcribe "$CLIP" -m "$model" --json 2>/dev/null); then
    printf '%-32s %8s %8s  %s\n' "$model" - - "FAIL: transcription error"
    failures=$((failures + 1))
    continue
  fi
  read -r seconds rtfx text < <(START="$start" /usr/bin/python3 -c '
import json, os, sys, time
elapsed = time.time() - float(os.environ["START"])
result = json.load(sys.stdin)
rtfx = result["durationSeconds"] / elapsed
print(f"{elapsed:.1f}", f"{rtfx:.1f}x", result["text"].lower())
' <<<"$json")
  missing=()
  for word in "${KEYWORDS[@]}"; do
    [[ "$text" == *"$word"* ]] || missing+=("$word")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    printf '%-32s %8s %8s  %s\n' "$model" "$seconds" "$rtfx" ok
  else
    printf '%-32s %8s %8s  %s\n' "$model" "$seconds" "$rtfx" "FAIL: missing ${missing[*]}"
    failures=$((failures + 1))
  fi
done

exit $((failures > 0))
