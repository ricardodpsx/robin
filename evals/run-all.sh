#!/usr/bin/env bash
# Runs every scenario (in parallel) and prints a summary.
#   evals/run-all.sh [--audio] [--no-judge]
set -euo pipefail
cd "$(dirname "$0")/.."
evals/run.sh --build-only
LOGDIR=$(mktemp -d)
# Audio runs are sequential (live transcription sessions + free-tier TTS quotas); text runs in parallel.
for s in evals/scenarios/*.json; do
  n=$(basename "$s" .json)
  if [[ " $* " == *" --audio "* ]]; then
    echo "running $n (audio)…"; evals/robin-eval "$s" "$@" > "$LOGDIR/$n.log" 2>&1
  else
    evals/robin-eval "$s" "$@" > "$LOGDIR/$n.log" 2>&1 &
  fi
done
wait
for f in "$LOGDIR"/*.log; do
  echo "━━ $(basename "$f" .log) ━━"
  grep -E "^Variant|^Checks|^Latency|^STT|^Judge:|^Turns|prep:.*files|FAILED" "$f" | sed 's/^/  /'
done
echo; echo "Full logs: $LOGDIR"
