#!/usr/bin/env bash
# Package the committed sources of three checkouts for a cluster without Git pushes.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Usage: $0 LAUNCHER_CHECKOUT VISUALIZATIONS_CHECKOUT DESTINATION.tar.gz" >&2
    exit 2
fi
project=$(cd "$(dirname "$0")/.." && pwd)
launcher=$(cd "$1" && pwd)
charts=$(cd "$2" && pwd)
archive=$3
[[ ! -e "$archive" ]] || { echo "Destination already exists" >&2; exit 1; }
git -C "$launcher" show HEAD:Project.toml | grep -Fx 'daily_reporting = "episodes-v1"' >/dev/null
git -C "$project" cat-file -e HEAD:scripts/replay_episode_reports.jl
git -C "$charts" cat-file -e HEAD:scripts/visualize_run.jl
# Deliberately omit user runs, LFS data, home directories, local config and Git metadata.
staging=$(mktemp -d)
function cleanup_episode_package() {
    python3 -c 'import shutil,sys;shutil.rmtree(sys.argv[1])' "$staging"
}
trap cleanup_episode_package EXIT
function copy_episode_sources() {
    local source=$1 name=$2
    shift 2
    git -C "$source" archive --prefix="$name/" HEAD Project.toml Manifest.toml README.md "$@" |
        tar -x -C "$staging"
    printf '%s %s\n' "$name" "$(git -C "$source" rev-parse HEAD)" >> "$staging/versions.txt"
}
copy_episode_sources "$launcher" MocosSimLauncher advanced_cli.jl src
copy_episode_sources "$project" MocosSimTemporalAdjustment scripts src gt docs/dec14-calibration.md
copy_episode_sources "$charts" MocosSimVisualizations scripts gt
tar -czf "$archive" -C "$staging" MocosSimLauncher MocosSimTemporalAdjustment MocosSimVisualizations versions.txt
cat "$staging/versions.txt"
