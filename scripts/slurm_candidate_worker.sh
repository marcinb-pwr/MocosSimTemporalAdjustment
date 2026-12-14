#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 11 ]; then
  echo "usage: slurm_candidate_worker.sh JULIA_BIN FIT_PROJECT WORKER_SOURCE LIST_FILE LAUNCHER_JULIA LAUNCHER_PROJECT ADVANCED_CLI TIMEOUT THREADS COMPILED_MODULES WRITE_SUMMARY" >&2
  exit 2
fi

julia_bin="$1"
fit_project="$2"
worker_source="$3"
shift 3

exec "$julia_bin" --startup-file=no --project="$fit_project" "$worker_source" "$@"
