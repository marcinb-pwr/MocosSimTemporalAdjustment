#!/usr/bin/env bash
# Run from a fresh detached TemporalAdjustment worktree in a private directory.
set -euo pipefail
umask 077

mode=${1:-check}
case "$mode" in
  check|submit|resume) work=$(cd "$(dirname "$0")/../.." && pwd -P) ;;
  controller) work=$2 ;;  # Slurm runs a spooled copy of this script.
  *) echo "Usage: bash scripts/stage1_wcss.sh check|submit|resume" >&2; exit 2 ;;
esac
repo="$work/MocosSimTemporalAdjustment"
launcher="$work/MocosSimLauncher"
root=$(dirname "$work")
julia="$root/julia-1.7.0/bin/julia"
job="s240-${work##*-}"
launcher_rev=bd1bdaddef39a2039eb236e87d19bd64e6bb8a47
export JULIA_DEPOT_PATH="${STAGE1_DEPOT:-$HOME/.julia-1.7.0:}"
export JULIA_LOAD_PATH="@:@stdlib" JULIA_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
# Use the same Git client and network configuration as the worktree fetches.
export JULIA_PKG_USE_CLI_GIT=true
export GIT_LFS_SKIP_SMUDGE=1
cd "$repo"
run_stage() {
    "$julia" --startup-file=no --project="$repo" "$repo/scripts/stage1_240.jl" "$1" "$work" "$job"
}
if [[ "$mode" == controller ]]; then
    run_stage --run
    exit 0
fi

[[ -x "$julia" ]] || { echo "Missing Julia at $julia" >&2; exit 1; }
[[ "$work" == */stage1-240-?????? ]] || { echo "Use a fresh stage1-240-XXXXXX directory" >&2; exit 1; }
echo "Working directory $work"
echo "Results $work/results"
echo "Resume with bash $repo/scripts/stage1_wcss.sh resume"

# Serialize submissions. A timed-out sbatch may already have scheduled an array.
exec 9>"$work/submit.lock"
flock -n 9 || { echo "Submission in progress" >&2; exit 1; }
if [[ "$mode" != check ]]; then
    command -v sbatch >/dev/null
    active=$(squeue --user="$USER" --noheader --format="%j")
    if grep -Fxq -e "$job" -e "$job-workers" <<< "$active"; then
        echo "Controller or workers for $job still in the queue. No submission." >&2
        exit 1
    fi
fi
if [[ -f "$work/results/starting_point_result.json" ]]; then
    echo "Finished. See $work/results/starting_point_result.json"
    exit 0
fi
if [[ "$mode" == submit && -e "$work/submission-attempted" ]]; then
    echo "Submission already attempted. Inspect squeue and use resume." >&2
    exit 1
fi
if [[ "$mode" == resume && ! -e "$work/submission-attempted" ]]; then
    echo "No previous submission. Use submit." >&2
    exit 1
fi

mkdir -p "$work/inputs" "$work/data" "$work/results"
hart="$work/hart-source"
if [[ -L "$hart" ]]; then
    # Read the previously verified PR #5 launcher in place. Its Manifest
    # can refer to a local MocosSim checkout next to it.
    launcher=$(cd "$hart/MocosSimLauncher" && pwd -P)
    STAGE1_CONTROL="$hart/results/best_unvalidated.json"
    STAGE1_TIMING="$hart/results/screen_result.json"
    STAGE1_DATA="$hart/data"
fi
copy_input() {
    local src=$1 dest=$2
    [[ -s "$dest" ]] && return 0
    [[ -s "$src" ]] || { echo "Missing input for $dest ($src)" >&2; exit 1; }
    cp "$src" "$dest.tmp"
    mv "$dest.tmp" "$dest"
}
copy_input "${STAGE1_CONTROL:-}" "$work/inputs/control.json"
copy_input "${STAGE1_TIMING:-}" "$work/inputs/timing.json"
for f in saxony_population_v6b.jld2 events_sax_school_class_v6b_20200903.jld2 COVIMOD_Germany_Waves3-7_NonHH_NonSchool.jld2; do
    src="${STAGE1_DATA:-$root/MocosSimTemporalAdjustment/experiments}/$f"
    [[ -L "$work/data/$f" ]] || ln -s "$src" "$work/data/$f"
    [[ -s "$work/data/$f" ]] || { echo "Missing data file $src" >&2; exit 1; }
done

if [[ ! -L "$hart" && ! -e "$launcher/.git" ]]; then
    old="$root/MocosSimLauncher"
    git -C "$old" fetch --no-tags origin "$launcher_rev"
    git -C "$old" worktree add --detach "$launcher" "$launcher_rev"
fi
[[ $(git -C "$launcher" rev-parse HEAD) == "$launcher_rev" ]] || { echo "Launcher revision mismatch" >&2; exit 1; }
git -C "$repo" diff --quiet HEAD -- Project.toml Manifest.toml src scripts experiments/stage1_240.toml experiments/stage1_240_hart.toml gt ||
    { echo "Changed stage 1 code, profile or data. Use a fresh checkout." >&2; exit 1; }
if [[ -L "$hart" ]]; then
    "$julia" --startup-file=no --project="$launcher" -e '
        using MocosSimLauncher, JSON, Random
        VERSION == v"1.7.0" || error("Expected Julia 1.7.0")
        cfg = JSON.parsefile(ARGS[1])
        params = MocosSimLauncher.read_params(cfg, MersenneTwister(42))
        params.household_timing == :hart_gamma || error("Expected Hart gamma timing")
        println("Hart gamma timing verified")
    ' "$work/inputs/control.json"
else
    git -C "$launcher" diff --quiet HEAD -- Project.toml Manifest.toml src scripts gt ||
        { echo "Changed launcher. Use a fresh checkout." >&2; exit 1; }
    "$julia" --startup-file=no --project="$launcher" -e '
        using Pkg
        VERSION == v"1.7.0" || error("Expected Julia 1.7.0")
        Pkg.instantiate()
        model = only(filter(p -> p.name == "MocosSim", collect(values(Pkg.dependencies()))))
        model.git_revision == "ce086f61c621004caab0541fbfac9c60eaec69d6" || error("Wrong MocosSim revision")
        using MocosSimLauncher, MocosSim
    '
fi
"$julia" --startup-file=no --project="$repo" -e 'using Pkg; Pkg.instantiate(); using MocosSimTemporalAdjustment'
run_stage --check
[[ "$mode" != check ]] || exit 0

echo "Job name $job"
touch "$work/submission-attempted"
if ! answer=$(sbatch --parsable --export=ALL --job-name="$job" --cpus-per-task=1 --mem=6G \
    --time=24:00:00 --chdir="$repo" --output="$work/controller-%j.log" \
    "$repo/scripts/stage1_wcss.sh" controller "$work"); then
    echo "Unknown submission status. Check squeue -u $USER for $job before resume." >&2
    exit 1
fi
id=${answer%%;*}
[[ "$id" =~ ^[0-9]+$ ]] || { echo "Unexpected reply $answer. Check squeue for $job." >&2; exit 1; }
echo "$id" >> "$work/controller-ids.txt"
echo "Submitted $id"
echo "tail -n 50 -F $work/controller-$id.log"
