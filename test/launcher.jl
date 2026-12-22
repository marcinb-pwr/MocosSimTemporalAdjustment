using JSON
using JLD2
using Random
using TOML

const MTA = MocosSimTemporalAdjustment

@testset "day increments, tolerance, failure and resume" begin
    @test day_horizons(start_day=3, step_days=3, end_day=8) == [3, 6, 8]
    @test_throws ArgumentError day_horizons(step_days=0)
    parameters = [Parameter(:x, 0, 1)]
    for options in (SearchOptions(horizons=[2, 2]), SearchOptions(initial_radius=NaN),
                    SearchOptions(score_tolerance=-1.0), SearchOptions(max_rounds_per_horizon=0))
        @test_throws ArgumentError temporal_search((args...) -> 0, parameters; options=options)
    end
    # Diversity fallback must not return an out-of-order archive or too many entries.
    candidates = [Candidate(Dict(:x=>x), score, 2, [score]) for (x, score) in [(0.0,0.0), (0.01,1.0), (1.0,2.0)]]
    @test getfield.(MTA._select(candidates, 3, 0.5, parameters), :score) == [0.0, 1.0, 2.0]
    @test length(MTA._select(candidates, 1, 0.5, parameters)) == 1
    scores = [0.1, Inf, 0.2]
    candidate = MTA._evaluate((args...) -> popfirst!(scores), Dict(:x=>0.5), 2, [1,2,3])
    @test isinf(candidate.score)
    @test candidate.replicate_scores == [0.1, Inf, 0.2]
    allowed_scores = [0.1, NaN, 0.3]
    partial = MTA._evaluate((args...) -> popfirst!(allowed_scores), Dict(:x=>0.5), 2,
                            [1,2,3]; min_successful_replicates=2, penalty=0.1)
    @test partial.score ≈ 0.3
    @test partial.replicate_scores == [0.1, Inf, 0.3]
    mktempdir() do directory
        options = SearchOptions(horizons=[2], random_starts=1, survivors=1,
            max_rounds_per_horizon=3, score_tolerance=0.2, checkpoint_dir=directory)
        calls = Ref(0)
        evaluator = (args...) -> (calls[] += 1; 0.1)
        temporal_search(evaluator, parameters; options=options)
        @test calls[] == 1
        impossible = (args...) -> 0.3
        @test_throws ErrorException temporal_search(impossible, parameters; options=options)
        saved = load_checkpoint(joinpath(directory, "stage_001_day_2.jls"))
        @test !saved.accepted && saved.rounds == 3
        @test_throws ArgumentError temporal_search(impossible, parameters; options=options,
            resume_from=joinpath(directory, "stage_001_day_2.jls"))
    end
    mktempdir() do directory
        options = SearchOptions(horizons=[2,4,6], random_starts=4, survivors=2,
            max_rounds_per_horizon=2, repetitions=2, seed=10, checkpoint_dir=directory)
        evaluator = (v,h,s) -> (v[:x] - 0.3)^2 + (s % 7) / 1000
        full = temporal_search(evaluator, parameters; options=options)
        resumed = temporal_search(evaluator, parameters; options=options,
            resume_from=joinpath(directory, "stage_001_day_2.jls"))
        @test getfield.(resumed, :values) == getfield.(full, :values)
        @test getfield.(resumed, :replicate_scores) == getfield.(full, :replicate_scores)
    end
end

function write_daily(path, values; metric="daily_detections", count=1)
    jldopen(path, "w"; compress=true) do file
        for id in 1:count
            group = JLD2.Group(file, string(id))
            group[metric] = values
        end
    end
end

@testset "index-preserving scoring and output validation" begin
    mktempdir() do directory
        csv = joinpath(directory, "gt.csv")
        write(csv, "day,value\n2,2\n3,-1\n4,4\n")
        @test isequal(load_observations(csv), [missing, 2.0, missing, 4.0])
        target = MetricTarget("daily_detections", load_observations(csv))
        path = joinpath(directory, "daily.jld2")
        write_daily(path, [99.,2.,99.,4.,999.])
        result = score_daily(path, [target], 4; smoothing_days=1)
        @test result.score == 0
        @test result.components[target.name]["days"] == [2,4]
        # Values after the fitting horizon must never influence the score or its scale.
        target2 = MetricTarget("daily_detections", [1.,2.,9999.]; scale=1.)
        write_daily(path, [1.,4.,-999.])
        @test score_daily(path, [target2], 2; smoothing_days=1).score ≈ sqrt(2.)
        @test_throws ErrorException score_daily(path, [target2], 3; smoothing_days=1)
        write_daily(path, [1.])
        @test_throws ErrorException score_daily(path, [target2], 2)
        write_daily(path, [1.,2.]; metric="daily_deaths")
        @test_throws ErrorException score_daily(path, [target2], 2)
        write_daily(path, [1.,2.]; count=2)
        @test_throws ErrorException score_daily(path, [target2], 2)
        @test score_daily(path, [target2], 2; smoothing_days=1, expected_trajectories=2).score == 0
        # Real launcher outputs use DEFLATE compression, unlike the old synthetic fixture.
        compressed = fill(2.0, 1000)
        write_daily(path, compressed)
        @test score_daily(path, [MetricTarget("daily_detections", compressed)], 28).score == 0
        write(csv, "day,value\n1,2\n1,3\n")
        @test_throws ArgumentError load_observations(csv)
        @test_throws ArgumentError MetricTarget("x", [NaN])
        @test_throws ArgumentError MetricTarget("x", [1.]; scale=0.)
    end
end

@testset "recent-window score detects persistent count bias" begin
    @test_throws ArgumentError ScoringOptions(recent_weight=0.25)
    mktempdir() do directory
        path = joinpath(directory, "daily.jld2")
        jldopen(path, "w") do file
            group = JLD2.Group(file, "1")
            group["daily_detections"] = [20., 20., 7., 7.]
            group["daily_infections"] = [50., 50., 21., 21.]
        end
        target = MetricTarget("daily_detections", [20., 20., 3., 3.])
        scoring = ScoringOptions(recent_days=2, recent_weight=0.25, bias_weight=0.5,
                                 recent_scale_floor_fraction=0.5)
        result = score_daily(path, [target], 4; smoothing_days=1, scoring, report_dark_figure=true)
        recent = result.components[target.name]["recent"]
        @test result.prefix_score ≈ sqrt(8) / 11.5
        @test result.score ≈ 0.75 * result.prefix_score + 0.75 * 4 / 5.75
        @test recent["days"] == [3, 4]
        @test recent["signed_mean_error"] == 4
        @test recent["cumulative_count_error"] == 8
        @test result.dark_figure.recent.ratio == 3
        @test result.dark_figure.recent.start_day == 3
        @test score_daily(path, [target], 4; smoothing_days=1).score == result.prefix_score
        missing_tail = MetricTarget("daily_detections", [20., 20., missing, missing])
        @test_throws ErrorException score_daily(path, [missing_tail], 4; smoothing_days=1, scoring)
    end
end

# This CLI fixture executes as a separate Julia process with the real adapter contract.
function fixture_project(directory)
    project = joinpath(directory, "launcher with spaces")
    mkpath(project)
    # Reuse this package's project so the fixture has exactly the tested JSON/JLD2 versions.
    for filename in ("Project.toml", "Manifest.toml")
        cp(joinpath(@__DIR__, "..", filename), joinpath(project, filename))
    end
    script = joinpath(project, "advanced_cli.jl")
    write(script, raw"""
using JSON, JLD2
config = JSON.parsefile(ARGS[1])
started = time()
sleep(Float64(get(config, "fixture_pause", 0.0)))
config["params_seed"] == get(config, "fixture_failed_seed", nothing) && exit(3)
mode = get(config, "fixture_mode", "ok")
mode == "timeout" && sleep(30)
mode == "exit" && (println(stderr, "fixture launcher dependency error"); exit(3))
mode == "missing" && exit(0)
daily = ARGS[findfirst(==("--output-daily"), ARGS)+1]
summary_idx = findfirst(==("--output-summary"), ARGS)
summary = summary_idx === nothing ? nothing : ARGS[summary_idx+1]
mode == "malformed" && (write(daily, "not JLD2"); exit(0))
n = config["num_trajectories"]
horizon = config["stop_simulation_time"]
jldopen(daily, "w") do file
    for id in 1:n
        group = JLD2.Group(file, string(id))
        group["daily_detections"] = fill(config["transmission_probabilities"]["school"], horizon)
        group["daily_age_35_59_deaths"] = fill(get(config["initial_conditions"], "death_multiplier", 0.0), horizon)
    end
end
if summary !== nothing
    jldopen(summary, "w") do file
        file["num_infections"] = zeros(Int, n)
    end
end
household_idx = findfirst(==("--output-household-attack-rate"), ARGS)
if household_idx !== nothing && mode != "missing-household"
    counts = (; households=0, contacts=0, secondary_cases=0, direct_cases=0, later_generation_cases=0,
        households_without_spread=0, excluded_recent_households=0, excluded_non_single_introductions=0,
        attack_rate=nothing)
    trajectories = [(; trajectory_id, households=counts, care_units=counts) for trajectory_id in 1:n]
    open(ARGS[household_idx+1], "w") do io
        JSON.print(io, (; method="single_introduction", horizon, followup_days=14,
                        last_infection_cutoff=horizon - 14, trajectories))
    end
end
open(joinpath(dirname(ARGS[1]), "worker_timing.json"), "w") do io
    JSON.print(io, Dict("started"=>started, "finished"=>time(), "pid"=>getpid()))
end
""")
    jldopen(joinpath(directory, "population.jld2"), "w") do file
        file["population"] = [1]
    end
    seed = Dict{String,Any}("population_path"=>"population.jld2", "stop_simulation_threshold"=>100,
        "transmission_probabilities"=>Dict{String,Any}("school"=>0.1),
        "mild_detection_prob"=>0.1, "contact_tracing"=>Dict("probability"=>0.1),
        "initial_conditions"=>Dict(), "imported_cases"=>[Dict("params"=>Dict("num_infections"=>1))])
    path = joinpath(directory, "seed.json")
    MTA._write_json(path, seed)
    project, path, seed
end

@testset "launcher input preflight" begin
    mktempdir() do directory
        project, seed_path, _ = fixture_project(directory)
        config = LauncherConfig(project_dir=project, base_config=seed_path)
        mappings = Dict(:school => "transmission_probabilities.school")
        targets = [MetricTarget("daily_detections", [1.0])]
        path = joinpath(directory, "population.jld2")
        for (contents, expected) in (
            ("version https://git-lfs.github.com/spec/v1\n", "Git LFS pointer"),
            ("not a JLD2 file", "cannot read launcher input population_path"),
        )
            write(path, contents)
            err = try
                LauncherEvaluator(config, mappings, targets)
                nothing
            catch exception
                exception
            end
            @test err isa ArgumentError
            message = sprint(showerror, err)
            @test occursin(expected, message)
            @test occursin(path, message)
        end
    end
end

@testset "subprocess launcher adapter and portable fit profile" begin
    mktempdir() do directory
        project, seed_path, seed = fixture_project(directory)
        target = MetricTarget("daily_detections", [0.25,0.25]; scale=1.)
        fixture_cli = cp(joinpath(project, "advanced_cli.jl"), joinpath(project, "fixture_cli.jl"))
        config = LauncherConfig(project_dir=project, base_config=seed_path, advanced_cli=fixture_cli,
            output_dir=joinpath(directory,"runs"), timeout_seconds=120., write_summary=true,
            write_household_attack_rate=true)
        evaluator = LauncherEvaluator(config, Dict(:school=>"transmission_probabilities.school"), [target]; smoothing_days=1)
        candidate = render_candidate(evaluator, Dict(:school=>0.25), 2, 37)
        @test candidate["params_seed"] == 37 && candidate["stop_simulation_time"] == 2
        @test candidate["population_path"] == joinpath(directory, "population.jld2")
        @test evaluator.base["transmission_probabilities"]["school"] == 0.1
        @test evaluator(Dict(:school=>0.25), 2, 37) == 0
        directories = readdir(config.output_dir; join=true)
        report = JSON.parsefile(joinpath(only(directories), "evaluation.json"))
        @test report["status"] == "completed" && report["exit_code"] == 0
        @test report["fitted_parameters"] == Dict("school"=>0.25)
        @test JSON.parsefile(joinpath(only(directories), "config_candidate.json"))["params_seed"] == 37
        @test report["household_attack_rate"] == JSON.parsefile(joinpath(only(directories), "household_attack_rate.json"))
        @test only(report["household_attack_rate"]["trajectories"])["households"]["attack_rate"] === nothing

        seed["fixture_mode"] = "missing-household"
        MTA._write_json(seed_path, seed)
        missing_summary = LauncherEvaluator(config, Dict(:school=>"transmission_probabilities.school"), [target])
        @test isinf(missing_summary(Dict(:school=>0.25), 2, 38))
        failed_dir = only(filter(path -> path != only(directories), readdir(config.output_dir; join=true)))
        @test occursin("household attack rate summary is missing", JSON.parsefile(joinpath(failed_dir, "evaluation.json"))["error"])

        for mode in ("exit", "missing", "malformed", "timeout")
            seed["fixture_mode"] = mode
            MTA._write_json(seed_path, seed)
            failure_config = LauncherConfig(project_dir=project, base_config=seed_path,
                output_dir=joinpath(directory, mode), timeout_seconds=mode == "timeout" ? 0.05 : 120.)
            failure = LauncherEvaluator(failure_config, Dict(:school=>"transmission_probabilities.school"), [target])
            @test isinf(failure(Dict(:school=>0.2), 2, 1))
            failure_report = JSON.parsefile(joinpath(only(readdir(failure_config.output_dir; join=true)), "evaluation.json"))
            @test failure_report["status"] == "failed"
            mode == "timeout" && @test failure_report["timed_out"]
            if mode == "exit"
                # All-failed candidates must surface the launcher error rather than suggest a looser tolerance.
                options = SearchOptions(horizons=[2], random_starts=1, survivors=1,
                    score_tolerance=0.2, checkpoint_dir=joinpath(directory, "failed-checkpoint"))
                err = try
                    temporal_search(failure, [Parameter(:school, 0, 1)]; options=options)
                    nothing
                catch exception
                    exception
                end
                @test err isa ErrorException
                message = sprint(showerror, err)
                @test occursin("All candidate evaluations failed", message)
                @test occursin("fixture launcher dependency error", message)
                @test occursin("evaluation.json", message)
            end
        end
        delete!(seed, "fixture_mode")
        MTA._write_json(seed_path, seed)
        # Indexed paths use one-based indexing and preserve the JSON integer type.
        mapped = LauncherEvaluator(config, Dict(:imports=>"imported_cases[1].params.num_infections"), [target]; integer_parameters=[:imports])
        @test render_candidate(mapped, Dict(:imports=>3.4), 2, 1)["imported_cases"][1]["params"]["num_infections"] === 3
        @test_throws ArgumentError LauncherEvaluator(config, Dict(:bad=>"does.not.exist"), [target])
        write(joinpath(directory, "gt.csv"), "day,value\n1,0.25\n2,0.25\n")
        profile = Dict("launcher"=>Dict("project_dir"=>project, "base_config"=>"seed.json", "output_dir"=>"fit-runs"),
            "search"=>Dict{String,Any}("start_day"=>2,"step_days"=>1,"end_day"=>2,"random_starts"=>1,"survivors"=>1),
            "parameters"=>[Dict("name"=>"school","path"=>"transmission_probabilities.school","lower"=>0.0,"upper"=>1.0)],
            "metrics"=>[Dict("name"=>"daily_detections","file"=>"gt.csv")])
        profile_path = joinpath(directory,"fit.toml")
        open(io -> TOML.print(io, profile), profile_path, "w")
        loaded = load_fit_config(profile_path)
        @test loaded.options.horizons == [2]
        @test !ispath(loaded.evaluator.config.output_dir)
        result = fit_launcher(profile_path)
        @test isfinite(first(result).score)
        @test isfile(joinpath(loaded.evaluator.config.output_dir, "best_config.json"))

        paired_seeds = rand(MersenneTwister(1), 1:typemax(Int32), 3)
        seed["fixture_failed_seed"] = first(paired_seeds)
        MTA._write_json(seed_path, seed)
        profile["search"]["repetitions"] = 3
        profile["search"]["min_successful_replicates"] = 2
        open(io -> TOML.print(io, profile), profile_path, "w")
        @test isfinite(first(fit_launcher(profile_path)).score)
        report = JSON.parsefile(joinpath(loaded.evaluator.config.output_dir, "fit_result.json"))
        @test report["replicate_scores"][1] === nothing
        @test report["data_score"] ≈ report["replicate_scores"][2]
        @test report["best_config_seed"] == paired_seeds[2]
        rendered = JSON.parsefile(joinpath(loaded.evaluator.config.output_dir, "best_config.json"))
        @test rendered["params_seed"] == paired_seeds[2]

        profile["search"]["include_base_candidate"] = true
        profile["scoring"] = Dict("recent_days" => 2, "recent_weight" => 0.25)
        open(io -> TOML.print(io, profile), profile_path, "w")
        updated = load_fit_config(profile_path)
        @test only(updated.initial) == Dict(:school => 0.1)
        @test updated.evaluator.scoring.recent_weight == 0.25
        checkpoint = joinpath(loaded.options.checkpoint_dir, "stage_001_day_2.jls")
        @test_throws ArgumentError fit_launcher(profile_path; resume_from=checkpoint)

        profile["search"]["tolerance"] = 0.1
        open(io -> TOML.print(io, profile), profile_path, "w")
        @test_throws ArgumentError load_fit_config(profile_path)
    end
end

@testset "episode series are coherent before scoring" begin
    values = Dict{String,Vector{Int}}("daily_first_infections"=>[1, 0])
    for (name, age_key) in (("infections","infections"), ("reinfections","reinfections"),
                           ("detections","detections"), ("deaths","deaths"),
                           ("hospitalizations","hospitalization_admissions"), ("hospital_releases","hospitalization_releases"))
        counts = name in ("infections","detections") ? [1,1] : name == "reinfections" ? [0,1] : [0,0]
        values["daily_$name"] = counts
        for age in ("00_04","05_14","15_34","35_59","60_79","80_plus")
            values["daily_age_$(age)_$age_key"] = age == "15_34" ? counts : [0,0]
        end
        for strain in ("chinese","british","delta","omicron")
            values["daily_variant_$(name)_$strain"] = strain == "delta" ? [counts[1],0] :
                strain == "omicron" ? [0,counts[2]] : [0,0]
        end
        name in ("detections", "deaths") && (values["daily_age_total_$name"] = counts)
    end
    @test isnothing(MTA._check_episode_series(values, 2))
    @test_throws ErrorException MTA._check_episode_series(Dict(), 2)
    for (key, bad) in (("daily_age_15_34_infections", [1,0]), ("daily_first_infections", [1,1]),
                       ("daily_variant_deaths_omicron", [1,1]), ("daily_age_total_detections", [1,0]))
        @test_throws ErrorException MTA._check_episode_series(merge(values, Dict(key=>bad)), 2)
    end
    # Totals alone cannot detect an earlier Delta detection relabelled as Omicron.
    wrong = merge(values, Dict("daily_variant_detections_delta"=>[0,0], "daily_variant_detections_omicron"=>[1,1]))
    @test_throws ErrorException MTA._check_episode_series(wrong, 2)
    mktempdir() do directory
        project, seed_path, _ = fixture_project(directory)
        config = LauncherConfig(project_dir=project, base_config=seed_path)
        evaluator = LauncherEvaluator(config, Dict(:school=>"transmission_probabilities.school"),
                                      [MetricTarget("daily_detections", [1,1])])
        @test isnothing(MTA._daily_reporting(evaluator))
        open(joinpath(project, "Project.toml"), "a") do io
            println(io, "\n[mocossim]\ndaily_reporting = \"episodes-v1\"")
        end
        @test MTA._daily_reporting(evaluator) == "episodes-v1"
        for (tag, data) in (("ok",values), ("legacy", Dict("daily_detections"=>[1,1])), ("wrong",wrong))
            path = joinpath(directory, tag * ".jld2")
            jldopen(path, "w") do f
                group = JLD2.Group(f, "1")
                for (key, counts) in data
                    group[key] = counts
                end
            end
            report = Dict{String,Any}()
            evaluate() = MTA._score_launcher_output(evaluator, report, path, 2, Dict(:school=>0.25), 3; reused=true)
            if tag == "ok"
                @test evaluate() == 0
                @test report["daily_reporting"] == "episodes-v1"
            else
                @test_throws ErrorException evaluate()
            end
        end
    end
end

@testset "old checkpoint scores cannot advance episode-based reporting" begin
    mktempdir() do directory
        temporal = [TemporalParameter(:transmission,"unused",0.05,1.0,[2,4],[0.5,0.5,0.5])]
        parameters = MTA._temporal_parameters(temporal)
        options = SearchOptions(horizons=[2,4], random_starts=1, survivors=1,
                                score_tolerance=1.0, checkpoint_dir=directory)
        calls = Int[]
        evaluate = (values, horizon, seed) -> (push!(calls,horizon); 0.1)
        temporal_search(evaluate, parameters; options, temporal)
        path = joinpath(directory, "stage_001_day_2.jls")
        saved = load_checkpoint(path)
        @test saved.accepted
        MTA._save_checkpoint(path, merge(saved, (; daily_reporting="other-method")))
        empty!(calls)
        @test_throws ArgumentError temporal_search(evaluate, parameters; options, temporal, resume_from=path)
        temporal_search(evaluate, parameters; options, temporal, warm_start_from=path)
        @test unique(calls) == [2,4]
    end
end
