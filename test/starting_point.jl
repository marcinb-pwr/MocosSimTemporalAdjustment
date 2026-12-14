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

        raw["starting_point"]["validation_repetitions"] = 2
        open(io -> TOML.print(io, raw), path, "w")
        @test_throws ArgumentError search_starting_point(path; check=true)
        raw["starting_point"]["validation_repetitions"] = 1
        raw["search"]["horizons"] = [2, 4, 5]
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
    plan = (; fit=(; evaluator=(; targets=[target], scoring=ScoringOptions(recent_days=2))),
        proposals=[center, trial], validation_horizons=[2, 4, 6], validation_majority=2,
        validation_seeds=[1, 2, 3], fresh_seeds=[3],
        relative_count_allowance=0.05, floors=Dict("daily_deaths" => 1.0),
        max_score_regression=0.03, minimum_improvement=0.02)
    function run_report(score, recent_loss, error)
        recent = Dict("days" => [5, 6], "cumulative_count_error" => error, "score" => recent_loss,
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
