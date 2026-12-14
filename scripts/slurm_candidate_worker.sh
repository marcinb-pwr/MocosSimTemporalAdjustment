#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 9 ]; then
  echo "usage: slurm_candidate_worker.sh JULIA_BIN LIST_FILE JULIA_BIN PROJECT_DIR ADVANCED_CLI TIMEOUT THREADS COMPILED_MODULES WRITE_SUMMARY" >&2
  exit 2
fi

JULIA_BIN="$1"
shift
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

exec "$JULIA_BIN" --startup-file=no --project="$REPO" \
  "$REPO/scripts/slurm_candidate_worker.jl" "$@"
