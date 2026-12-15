@testset "joint starting point and independent validation" begin
    mktempdir() do directory
        project, seed_path, seed = fixture_project(directory)
        seed["params_seed"] = 42
        seed["stop_simulation_time"] = 730
        seed["household_params"] = Dict("holidays_start_stop" => [1, 3])
        MTA._write_json(seed_path, seed)
        write(joinpath(directory, "observed.csv"),
            "day,value\n" * join(["$day,0.3\n" for day in 1:6]))
        raw = Dict{String,Any}(
            "launcher" => Dict("project_dir" => project, "base_config" => "seed.json",
                               "output_dir" => "runs"),
            "execution" => Dict("max_workers" => 2, "progress" => false),
            "search" => Dict("horizons" => [2, 4, 6], "random_starts" => 1,
                             "survivors" => 1, "repetitions" => 2),
            "parameters" => [Dict("name" => "school", "path" => "transmission_probabilities.school",
                                  "lower" => 0.1, "upper" => 0.5)],
            "metrics" => [Dict("name" => "daily_detections", "file" => "observed.csv")],
            "scoring" => Dict("smoothing_days" => 1, "recent_days" => 2))
        open(io -> TOML.print(io, raw), joinpath(directory, "fit.toml"), "w")
        raw["starting_point"] = Dict("validation_repetitions" => 1, "fit_profile" => "fit.toml",
            "wide" => Dict("random_starts" => 99, "survivors" => 9, "max_workers" => 100))
        path = joinpath(directory, "start.toml")
        open(io -> TOML.print(io, raw), path, "w")

        plan = search_starting_point(path; check=true)
        @test (plan.max_screen, plan.max_validation) == (8, 10)
        @test isempty(intersect(plan.screen_seeds, plan.fresh_seeds))
        @test vcat(plan.screen_seeds, plan.fresh_seeds) == plan.validation_seeds
        @test !ispath(plan.fit.evaluator.config.output_dir)
        @test last(plan.proposals)[:school] ≈ 0.3
        wide = search_starting_point(path; check=true, wide=true)
        @test (wide.max_screen, wide.max_validation) == (400, 50)
        @test wide.fit.execution.max_workers == 100
        @test (wide.screen_pairs, wide.validation_pairs, wide.validation_majority) == (2, 2, 2)
        @test wide.validation_seeds == plan.validation_seeds
        @test !ispath(wide.fit.evaluator.config.output_dir)
        result = search_starting_point(path)
        @test result.status == "validated"
        report = JSON.parsefile(joinpath(result.directory, "starting_point_result.json"))
        @test report["scheduled_simulations"] == 18
        @test report["passing_candidates"] == [2]
        @test report["fresh_seeds"] == plan.fresh_seeds
        launches = [(run["horizon"], run["seed"], run["fitted_parameters"])
                    for run in (JSON.parsefile(joinpath(root, "evaluation.json"))
                                for (root, _, files) in walkdir(result.directory)
                                if "evaluation.json" in files)]
        @test length(launches) == length(unique(launches)) == 18
        @test Set(getindex.(launches, 2)) == Set(plan.validation_seeds)
        selected = JSON.parsefile(result.seed_path)
        @test selected["transmission_probabilities"]["school"] ≈ 0.3
        @test selected["params_seed"] == 42 && selected["stop_simulation_time"] == 730
        @test selected["household_params"] == seed["household_params"]
        @test load_fit_config(result.fit_profile).evaluator.base == selected

        interrupted = joinpath(directory, "interrupted")
        mkpath(joinpath(interrupted, "screen"))
        cp(joinpath(result.directory, "screen", "day_2"), joinpath(interrupted, "screen", "day_2"))
        cp(joinpath(result.directory, "validation"), joinpath(interrupted, "validation"))
        partial_output = mkpath(joinpath(interrupted, "screen", "day_4", "interrupted-worker"))
        original_day_4 = joinpath(result.directory, "screen", "day_4")
        example = first(readdir(original_day_4; join=true))
        cp(joinpath(example, "config_candidate.json"), joinpath(partial_output, "config_candidate.json"))

        validation_day = joinpath(interrupted, "validation", "day_6")
        failed = first(directory for directory in readdir(validation_day; join=true)
            if JSON.parsefile(joinpath(directory, "evaluation.json"))["seed"] == first(plan.screen_seeds))
        failed_report = JSON.parsefile(joinpath(failed, "evaluation.json"))
        failed_report["status"] = "failed"
        failed_report["score"] = nothing
        MTA._write_json(joinpath(failed, "evaluation.json"), failed_report)

        preflight = search_starting_point(path; check=true, resume_from=interrupted)
        @test preflight.validation_seeds == plan.validation_seeds
        resumed = search_starting_point(path; resume_from=interrupted)
        @test resumed.status == result.status
        resumed_report = JSON.parsefile(joinpath(resumed.directory, "starting_point_result.json"))
        @test resumed_report["reused_simulations"] == 14
        @test resumed_report["scheduled_simulations"] == 4
        @test resumed_report["resume_from"] == interrupted
        @test JSON.parsefile(resumed.seed_path) == selected
        @test isempty(filter(endswith(".jld2"),
            readdir(joinpath(resumed.directory, "screen", "day_2", "reused", "1"))))

        retry_source = joinpath(directory, "retry_source")
        cp(result.directory, retry_source)
        late = first(readdir(joinpath(retry_source, "validation", "day_2"); join=true))
        late_report = JSON.parsefile(joinpath(late, "evaluation.json"))
        late_report["status"] = "failed"
        late_report["score"] = nothing
        MTA._write_json(joinpath(late, "evaluation.json"), late_report)
        MTA._write_json(joinpath(late, "worker_status.json"), Dict("status" => "completed", "exit_code" => 0))

        unreported = first(readdir(joinpath(retry_source, "screen", "day_4"); join=true))
        rm(joinpath(unreported, "evaluation.json"))
        MTA._write_json(joinpath(unreported, "worker_status.json"), Dict("status" => "completed", "exit_code" => 0))
        missing = first(readdir(joinpath(retry_source, "validation", "day_6"); join=true))
        rm(joinpath(missing, "output_daily.jld2"))

        mktemp() do _, io
            redirect_stdout(io) do
                search_starting_point(path; check=true, resume_from=retry_source, retry_missing=true)
            end
            seekstart(io)
            diagnostics = read(io, String)
            @test occursin("screen day=4 reused=4 recovered=1 retry=0", diagnostics)
            @test occursin("validation day=2 reused=2 recovered=1 retry=0", diagnostics)
            @test occursin("Will schedule 1 simulations", diagnostics)
        end
        retried = search_starting_point(path; resume_from=retry_source, retry_missing=true)
        @test retried.status == "validated"
        retried_report = JSON.parsefile(joinpath(retried.directory, "starting_point_result.json"))
        @test retried_report["scheduled_simulations"] == 1
        @test retried_report["reused_simulations"] == 17
        @test retried_report["recovered_simulations"] == 2
        @test JSON.parsefile(retried.seed_path) == selected
        @test JSON.parsefile(joinpath(late, "evaluation.json"))["status"] == "failed"
        @test !isfile(joinpath(unreported, "evaluation.json"))

        raw["starting_point"]["objective"] = "cumulative_counts"
        raw["scoring"]["recent_days"] = 0
        open(io -> TOML.print(io, raw), path, "w")
        rescored = search_starting_point(path; resume_from=result.directory, retry_missing=true)
        cumulative = JSON.parsefile(joinpath(rescored.directory, "starting_point_result.json"))
        @test rescored.status == "validated" && cumulative["scheduled_simulations"] == 0
        @test cumulative["objective"] == "cumulative_counts"
        @test cumulative["reused_simulations"] == 18
        cumulative_evidence = cumulative["candidates"][2]["evidence"]
        @test getindex.(cumulative_evidence, "median_delta") ≈ [-0.4, -2 / 3, -2 / 3]
        @test all(only(e["count_errors"])["window"] == "prefix" for e in cumulative_evidence)
        @test load_fit_config(rescored.fit_profile).evaluator.scoring.recent_days == 2
        delete!(raw["starting_point"], "objective")
        raw["scoring"]["recent_days"] = 2

        raw["starting_point"]["validation_repetitions"] = 2
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)
        raw["starting_point"]["validation_repetitions"] = 1
        raw["search"]["horizons"] = [2, 4, 5]
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)
    end
end

@testset "paired scalar search and age-aware fit handoff" begin
    mktempdir() do directory
        project, seed_path, seed = fixture_project(directory)
        seed["initial_conditions"]["death_multiplier"] = 1.0
        seed["household_params"] = Dict("holidays_start_stop" => [1, 3])
        MTA._write_json(seed_path, seed)
        write(joinpath(directory, "cases.csv"), "day,value\n" * join(["$day,0.3\n" for day in 1:6]))
        write(joinpath(directory, "deaths.csv"), "day,value\n" * join(["$day,0.6\n" for day in 1:6]))
        parameters = [
            Dict("name" => "school", "path" => "transmission_probabilities.school",
                 "lower" => 0.08, "upper" => 0.42),
            Dict("name" => "severity", "path" => "initial_conditions.death_multiplier",
                 "lower" => 0.4, "upper" => 1.2),
        ]
        raw = Dict{String,Any}(
            "launcher" => Dict{String,Any}("project_dir" => project, "base_config" => "seed.json",
                                           "output_dir" => "runs"),
            "execution" => Dict("max_workers" => 4, "progress" => false),
            "search" => Dict("horizons" => [2, 4, 6], "random_starts" => 4,
                             "survivors" => 2, "repetitions" => 2),
            "parameters" => parameters,
            "metrics" => [Dict("name" => "daily_detections", "file" => "cases.csv")],
            "scoring" => Dict("smoothing_days" => 1, "recent_days" => 2))
        template_dir = mkdir(joinpath(directory, "templates"))
        template = deepcopy(raw)
        template["launcher"]["base_config"] = "../seed.json"
        template["metrics"][1]["file"] = "../cases.csv"
        open(io -> TOML.print(io, template), joinpath(template_dir, "fit.toml"), "w")
        raw["metrics"] = vcat(raw["metrics"],
            [Dict("name" => "daily_age_35_59_deaths", "file" => "deaths.csv")])
        raw["starting_point"] = Dict(
            "control" => Dict("school" => 0.12),
            "trials" => [Dict("school" => 0.3), Dict("school" => 0.3, "severity" => 0.6)],
            "paired_parameter" => "severity",
            "fit_profile" => "templates/fit.toml",
            "fit_use_starting_metrics" => true,
            "fit_overrides" => Dict("execution" => Dict("max_workers" => 32)))
        path = joinpath(directory, "start.toml")
        open(io -> TOML.print(io, raw), path, "w")

        plan = search_starting_point(path; check=true)
        @test (plan.max_screen, plan.max_validation) == (20, 15)
        @test first(plan.proposals) == Dict(:school => 0.12, :severity => 1.0)
        @test plan.proposals[4][:school] == plan.proposals[5][:school]
        @test plan.proposals[4][:severity] != plan.proposals[5][:severity] == 1.0
        @test length(plan.validation_seeds) == 3

        result = search_starting_point(path)
        @test result.status == "validated"
        report = JSON.parsefile(joinpath(result.directory, "starting_point_result.json"))
        screen = JSON.parsefile(joinpath(result.directory, "screen_result.json"))
        @test screen["finalists"] == [3, 2]
        @test any(pair -> pair["fixed_index"] == 2 && pair["varied_index"] == 3 &&
                          all(e -> e["median_delta"] ≈ -0.2, pair["evidence"]), screen["matched_pairs"])
        @test report["passing_candidates"] == [3, 2]
        @test report["best_varied_index"] == 3
        @test report["selected_index"] == report["best_fixed_index"] == 2
        @test report["control_values"] == Dict("school" => 0.12, "severity" => 1.0)
        fit = load_fit_config(result.fit_profile)
        @test fit.evaluator.base["initial_conditions"]["death_multiplier"] == 1.0
        @test fit.evaluator.base["household_params"] == seed["household_params"]
        @test getfield.(fit.evaluator.targets, :name) == ["daily_detections", "daily_age_35_59_deaths"]
        @test fit.execution.max_workers == 32

        raw["starting_point"]["prefer_control_value"] = false
        raw["launcher"]["write_household_attack_rate"] = true
        open(io -> TOML.print(io, raw), path, "w")
        ranked = search_starting_point(path; resume_from=result.directory)
        ranked_report = JSON.parsefile(joinpath(ranked.directory, "starting_point_result.json"))
        @test ranked.status == "validated"
        @test ranked_report["selected_index"] == ranked_report["best_varied_index"] == 3
        @test ranked_report["best_fixed_index"] == 2
        @test ranked_report["scheduled_simulations"] == 0
        @test JSON.parsefile(ranked.seed_path)["initial_conditions"]["death_multiplier"] == 0.6
        @test load_fit_config(ranked.fit_profile).evaluator.config.write_household_attack_rate
        saved_reports = [JSON.parsefile(joinpath(root, "evaluation.json"))
                         for (root, _, files) in walkdir(ranked.directory) if "evaluation.json" in files]
        @test all(report["household_attack_rate"] === nothing for report in saved_reports)

        raw["starting_point"]["control"]["school"] = 0.6
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)

        raw["starting_point"]["control"]["school"] = 0.12
        raw["parameters"][2]["upper"] = 1.5
        raw["search"]["random_starts"] = 8
        raw["search"]["survivors"] = 8
        raw["starting_point"]["trials"] = [Dict("school" => 0.3)]
        raw["starting_point"]["paired_values"] = [1.2, 1.5, 1.0]
        open(io -> TOML.print(io, raw), path, "w")
        exact = search_starting_point(path; check=true)
        @test (exact.max_screen, exact.max_validation) == (36, 45)
        @test exact.paired_values == [1.0, 1.2, 1.5]
        @test first(exact.proposals) == first(plan.proposals)
        @test exact.validation_seeds == plan.validation_seeds
        @test length(unique(values[:school] for values in exact.proposals)) == 3
        @test all([values[:severity] for values in exact.proposals if values[:school] == school] == exact.paired_values
                  for school in unique(values[:school] for values in exact.proposals))
        rows = [(; index, values, evidence=[(; horizon=4, deltas=fill(-values[:severity], 2))])
                for (index, values) in enumerate(exact.proposals)]
        pairs = MTA._starting_matched_pairs(exact, rows)
        @test length(pairs) == 6
        @test all(rows[pair.fixed_index].values[:school] == rows[pair.varied_index].values[:school] &&
                  only(pair.evidence).median_delta ≈ 1.0 - rows[pair.varied_index].values[:severity] for pair in pairs)

        raw["search"]["random_starts"] = 7
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)
        raw["search"]["random_starts"] = 8
        raw["starting_point"]["paired_values"] = [1.0, 1.2, 1.6]
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)
    end
end

@testset "starting point bounds, paired losses and count guard" begin
    p = [Parameter(:a, 0.01, 1.0; scale=:log), Parameter(:b, 1, 10)]
    center = Dict(:a => 0.3, :b => 5.0)
    points = MTA._starting_design(MersenneTwister(32), p, center, Set([:b]), 8, 0.1)
    @test all(v -> 0.27 <= v[:a] <= 0.33 && v[:b] == 5, points)
    @test length(unique(points)) == 8
    @test points == MTA._starting_design(MersenneTwister(32), p, center, Set([:b]), 8, 0.1)

    trial = Dict(:a => 0.4, :b => 5.0)
    target = MetricTarget("daily_deaths", fill(10.0, 6))
    plan = (; objective=:trajectory, fit=(; evaluator=(; targets=[target], scoring=ScoringOptions(recent_days=2))),
        proposals=[center, trial], validation_horizons=[2, 4, 6], validation_majority=2,
        validation_seeds=[1, 2, 3], fresh_seeds=[3],
        relative_count_allowance=0.05, floors=Dict("daily_deaths" => 1.0),
        max_score_regression=0.03, minimum_improvement=0.02)
    function run_report(score, recent_loss, error; recent_error=error)
        recent = Dict("days" => [5, 6], "cumulative_count_error" => recent_error, "score" => recent_loss,
                      "normalized_signed_bias" => 0.0)
        Dict("score" => score, "metrics" => Dict("daily_deaths" =>
            Dict("days" => collect(1:6), "cumulative_count_error" => error, "recent" => recent)))
    end
    reports = Dict((s, center) => run_report(0.5, 0.2, 5) for s in 1:3)
    reports[(1, trial)] = run_report(0.2, 0.1, -8)
    reports[(3, trial)] = run_report(0.3, 0.1, -12)
    end_window = MTA._starting_comparison(plan, reports, trial, [1, 2, 3], 6, 2)
    @test end_window.paired_seeds == [1, 3]
    @test end_window.deltas[2] === nothing
    @test end_window.median_delta ≈ -0.1
    @test only(end_window.count_errors).added_error == 5
    @test !MTA._starting_comparison(plan, reports, trial, [1, 2, 3], 6, 2;
                                    required_seeds=[2]).enough_pairs
    prefix = MTA._starting_comparison(plan, reports, trial, [1, 2, 3], 4, 2)
    @test prefix.median_delta ≈ -0.25
    @test length(prefix.count_errors) == 2
    @test !MTA._starting_validated(plan, (; complete=true, evidence=[prefix, prefix, end_window]))
    delete!(reports, (3, trial))
    @test !MTA._starting_comparison(plan, reports, trial, [1, 2, 3], 6, 2).enough_pairs

    cumulative = merge(plan, (; objective=:cumulative_counts))
    for seed in 1:3
        reports[(seed, center)] = run_report(0.1, 0.1, 6; recent_error=0)
        reports[(seed, trial)] = run_report(3.0, 3.0, 0; recent_error=20)
    end
    later = MTA._starting_comparison(cumulative, reports, trial, [1, 2, 3], 6, 2; required_seeds=[3])
    @test later.median_delta ≈ -0.1
    @test only(later.count_errors).window == :prefix
    @test only(later.count_errors).added_error == -6
    @test !MTA._starting_regression(cumulative, later)
end

@testset "validation requires improvement on the fresh seed" begin
    plan = (; minimum_improvement=0.02, max_score_regression=0.03, validation_majority=2,
        validation_seeds=[1, 2, 3], fresh_seeds=[3])
    window = (; median_delta=-0.06, count_errors=[], deltas=[-0.1, -0.06, -0.05])
    row = (; complete=true, evidence=fill(window, 3))
    @test MTA._starting_validated(plan, row)
    @test !MTA._starting_validated(plan, merge(row, (; complete=false)))
    window.deltas[3] = 0.01
    @test !MTA._starting_validated(plan, row)
end
