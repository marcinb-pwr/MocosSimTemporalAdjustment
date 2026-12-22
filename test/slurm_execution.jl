@testset "optional Slurm candidate-array backend" begin
    @test ExecutionOptions().backend == :local
    @test_throws ArgumentError ExecutionOptions(backend=:invalid)
    @test_throws ArgumentError ExecutionOptions(backend=:slurm)
    @test_throws ArgumentError SlurmOptions(cpus_per_task=0)

    mktempdir() do directory
        project, seed_path, seed = fixture_project(directory)
        fake_sbatch = joinpath(directory, "sbatch-fixture")
        fake_squeue = joinpath(directory, "squeue-fixture")
        write(fake_sbatch, raw"""#!/bin/sh
set -eu
printf '%s\n' "$@" > "$(dirname "$0")/submitted-args"
printf '90001;fixture-cluster\n'
""")
        # The controller must poll Slurm before any worker status is available.
        write(fake_squeue, raw"""#!/usr/bin/env bash
set -eu
[ "$*" = "-h -j 90001 -o %i" ]
marker="$(dirname "$0")/queue-timeout"
if [ ! -e "$marker" ]; then
  touch "$marker"
  printf '%s\n' 'slurm_load_jobs error: Socket timed out on send/recv operation' >&2
  exit 1
fi
empty_marker="$(dirname "$0")/queue-empty"
if [ ! -e "$empty_marker" ]; then
  touch "$empty_marker"
  exit 0
fi
mapfile -t submit_args < "$(dirname "$0")/submitted-args"
set -- "${submit_args[@]}"
array=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --array=*) array="${1#--array=}" ;;
    --*) ;;
    *) break ;;
  esac
  shift
done
worker="$(mktemp)"
trap 'rm -f "$worker"' EXIT
cp "$1" "$worker"
chmod +x "$worker"
shift
range="${array%%\%*}"
last="${range#*-}"
index=0
while [ "$index" -le "$last" ]; do
  SLURM_ARRAY_TASK_ID="$index" "$worker" "$@" || true
  index=$((index + 1))
done
printf '90001_0\n'
""")
        chmod(fake_sbatch, 0o755)
        chmod(fake_squeue, 0o755)

        fixture_cli = cp(joinpath(project, "advanced_cli.jl"), joinpath(project, "fixture_cli.jl"))
        config = LauncherConfig(project_dir=project, base_config=seed_path, advanced_cli=fixture_cli,
            output_dir=joinpath(directory, "slurm-runs"), timeout_seconds=120., write_household_attack_rate=true)
        policy = MTA.AdaptiveCheckpoints(mode="enforce", anchors=[2], window_days=1,
            limits=Dict("daily_detections" => MTA.CountLimit(relative=0.2, floor=1)))
        evaluator = LauncherEvaluator(config,
            Dict(:school => "transmission_probabilities.school"),
            [MetricTarget("daily_detections", fill(0.25, 2); scale=1.)];
            smoothing_days=1, checkpoint_policy=policy)
        execution = ExecutionOptions(backend=:slurm, max_workers=2,
            slurm=SlurmOptions(submit_command=fake_sbatch, queue_command=fake_squeue,
                cancel_command="/usr/bin/true", cpus_per_task=1, memory="2G",
                sbatch_args=["--account=fixture"],
                time_limit="00:05:00", poll_interval_seconds=0.01,
                wait_timeout_seconds=60.))
        proposals = [Dict(:school => value) for value in (0.25, 0.5)]
        candidates = MTA._evaluate_candidates(evaluator, proposals, 2, [37, 38], execution)
        @test isfile(joinpath(directory, "queue-timeout"))
        @test isfile(joinpath(directory, "queue-empty"))
        @test getfield.(candidates, :score) ≈ [0.0, 0.25]
        assessment = MTA._candidate_checkpoint(evaluator, first(candidates), [37, 38], 0.1)
        @test assessment.decision === :confirmed && assessment.replicate_seeds == [37, 38]
        @test all(candidate.replicate_scores == fill(candidate.score, 2) for candidate in candidates)
        @test isempty(evaluator.active_slurm_jobs)
        evaluation_reports = String[]
        for (root, _, files) in walkdir(config.output_dir)
            "evaluation.json" in files && push!(evaluation_reports, joinpath(root, "evaluation.json"))
        end
        @test length(evaluation_reports) == 4
        @test all(JSON.parsefile(path)["status"] == "completed" for path in evaluation_reports)
        @test all(JSON.parsefile(path)["elapsed_seconds"] > 0 for path in evaluation_reports)
        @test all(path -> JSON.parsefile(path)["household_attack_rate"] ==
                  JSON.parsefile(joinpath(dirname(path), "household_attack_rate.json")), evaluation_reports)

        seed["fixture_failed_seed"] = 37
        MTA._write_json(seed_path, seed)
        failed_config = LauncherConfig(project_dir=project, base_config=seed_path,
            output_dir=joinpath(directory, "slurm-failed-runs"), timeout_seconds=120.)
        failed_evaluator = LauncherEvaluator(failed_config,
            Dict(:school => "transmission_probabilities.school"),
            [MetricTarget("daily_detections", fill(0.25, 2); scale=1.)]; smoothing_days=1)
        partial = MTA._evaluate_candidates(failed_evaluator, [Dict(:school => 0.25)],
            2, [37, 38], execution; min_successful_replicates=1)
        @test only(partial).replicate_scores == [Inf, 0.0]
        @test only(partial).score == 0.0
        rejected = MTA._evaluate_candidates(failed_evaluator, [Dict(:school => 0.25)],
            2, [37, 38], execution; min_successful_replicates=2)
        @test isinf(only(rejected).score)

        observations = joinpath(directory, "observed.csv")
        write(observations, "day,value\n1,0.25\n2,0.25\n")
        profile = Dict{String,Any}(
            "launcher" => Dict("project_dir" => project, "base_config" => seed_path,
                               "output_dir" => joinpath(directory, "profile-runs")),
            "execution" => Dict("backend" => "slurm", "batch_size" => 2,
                "slurm" => Dict("cpus_per_task" => 1, "memory" => "2G",
                                "sbatch_args" => ["--account=fixture"],
                                "time_limit" => "00:05:00")),
            "search" => Dict("horizons" => [2], "random_starts" => 1, "survivors" => 1),
            "parameters" => [Dict("name" => "school",
                "path" => "transmission_probabilities.school", "lower" => 0.0, "upper" => 1.0)],
            "metrics" => [Dict("name" => "daily_detections", "file" => observations)])
        profile_path = joinpath(directory, "slurm-profile.toml")
        open(io -> TOML.print(io, profile), profile_path, "w")
        loaded = load_fit_config(profile_path)
        @test loaded.execution.backend == :slurm
        @test loaded.execution.max_workers == 2
        @test loaded.execution.slurm.memory == "2G"
        @test loaded.execution.slurm.sbatch_args == ["--account=fixture"]

        fail_once = raw"""set -eu
marker="$(dirname "$0")/submitted-once"
if [ ! -e "$marker" ]; then
  touch "$marker"
  exit 1
fi
"""
        write(fake_sbatch, replace(read(fake_sbatch, String), "set -eu\n" => fail_once; count=1))
        policy = MTA.AdaptiveCheckpoints(mode="autonomous", anchors=[2], window_days=1,
            limits=Dict("daily_detections" => MTA.CountLimit(relative=0.2, floor=1)))
        automatic = LauncherEvaluator(config,
            Dict(:school => "transmission_probabilities.school"),
            [MetricTarget("daily_detections", fill(0.25, 2); scale=1.)];
            smoothing_days=1, checkpoint_policy=policy)
        options = SearchOptions(horizons=[2], random_starts=1, survivors=1,
            checkpoint_dir=joinpath(directory, "autonomous"))
        best = first(temporal_search(automatic, [Parameter(:school, 0.1, 0.5)]; options,
                                     execution, initial=[Dict(:school => 0.25)]))
        @test iszero(best.score)
        saved = load_checkpoint(joinpath(options.checkpoint_dir,"stage_001_day_2.jls"))
        @test saved.accepted && length(saved.submission_errors) == length(saved.failed_batches) == 1
    end
end
