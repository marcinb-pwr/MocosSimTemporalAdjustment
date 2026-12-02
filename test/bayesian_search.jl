@testset "Bayesian fitting learns in stages and resumes with the same proposals" begin
    mktempdir() do directory
        temporal = [TemporalParameter(:transmission, "unused", 0.05, 1.0, [2, 4], [0.6, 0.6, 0.7])]
        controls = TemporalControls(max_step=0.15)
        parameters = vcat([Parameter(:x, 0, 1)], MTA._temporal_parameters(temporal))
        options = SearchOptions(horizons=[2, 4], survivors=3, random_starts=8, trials_per_survivor=2,
            max_rounds_per_horizon=2, repetitions=2, seed=3, checkpoint_dir=directory)
        evaluator = (values, day, seed) -> begin
            active = day == 2 ? :transmission_1 : :transmission_2
            (values[:x] - 0.3)^2 + (values[active] - 0.65)^2 + (seed % 5) / 1000
        end

        temporal_search(evaluator, parameters; options, temporal, temporal_controls=controls,
                        optimizer=:bayesian, bayesian_batch_size=3)
        first_path = joinpath(directory, "stage_001_day_2.jls")
        final_path = joinpath(directory, "stage_002_day_4.jls")
        first_stage = load_checkpoint(first_path)
        full = load_checkpoint(final_path)
        @test first_stage.optimizer === :bayesian && first_stage.bayesian_batch_size == 3
        @test length(first(first_stage.round_evaluations)) == options.random_starts
        @test full.bayesian_batch_size == 3
        @test length(first(full.round_evaluations)) == options.survivors * (1 + options.trials_per_survivor) + 2
        inherited = Set(c.values[:transmission_1] for c in first_stage.survivors)
        @test length(inherited) > 1
        evaluated = vcat(full.round_evaluations...)
        @test all(c -> c.values[:transmission_1] in inherited &&
            abs(c.values[:transmission_2] - c.values[:transmission_1]) <= 0.15 + eps() &&
            c.values[:transmission_3] == 0.7, evaluated)
        @test length(unique(c -> (c.values[:x], c.values[:transmission_1], c.values[:transmission_2]),
                             evaluated)) == length(evaluated)
        @test first(full.survivors).score == minimum(c.score for c in evaluated)

        temporal_search(evaluator, parameters; options, temporal, temporal_controls=controls,
                        resume_from=first_path, execution=ExecutionOptions(max_workers=2))
        resumed = load_checkpoint(final_path)
        points(stage) = [[(c.values, c.score, c.replicate_scores) for c in round]
                         for round in stage.round_evaluations]
        @test resumed.replicate_seeds == full.replicate_seeds
        @test points(resumed) == points(full)

        @test_throws ArgumentError temporal_search(evaluator, parameters;
            options, temporal, temporal_controls=controls, resume_from=first_path, optimizer=:heuristic)
        @test_throws ArgumentError temporal_search(evaluator, parameters;
            options, temporal, temporal_controls=controls, resume_from=first_path, bayesian_batch_size=4)
        temporal_search(evaluator, parameters; options, temporal, temporal_controls=controls,
                        warm_start_from=first_path, optimizer=:bayesian, bayesian_batch_size=4)
        @test load_checkpoint(final_path).bayesian_batch_size == 4
    end
end

@testset "Bayesian batching respects early tolerance and failed evaluations" begin
    mktempdir() do directory
        parameters = [Parameter(:x, 0, 1)]
        options = SearchOptions(horizons=[2], random_starts=12, max_rounds_per_horizon=3,
            score_tolerance=0.1, checkpoint_dir=directory)
        result = temporal_search((v, h, s) -> 0.0, parameters;
                                 options, optimizer=:bayesian, bayesian_batch_size=3)
        stage = load_checkpoint(joinpath(directory, "stage_001_day_2.jls"))
        @test !isempty(result) && stage.tolerance_met
        @test length(only(stage.round_evaluations)) == 3
        @test_throws ErrorException temporal_search((v, h, s) -> Inf, parameters;
            options, optimizer=:bayesian, bayesian_batch_size=3)
        failed = load_checkpoint(joinpath(directory, "stage_001_day_2.jls"))
        @test !failed.accepted && isempty(failed.survivors)
        @test all(c -> isinf(c.score), vcat(failed.round_evaluations...))
    end
end

@testset "Bayesian fitting models frozen history, excluding future entries" begin
    t = TemporalParameter(:school, "unused", 0.05, 1.0, [2, 4], [0.6, 0.6, 0.7])
    parameters = vcat([Parameter(:x, 0, 1)], MTA._temporal_parameters([t]))
    active = MTA._active_parameters(parameters, [t], 4)
    encode = MTA._bayesian_encoder(parameters, active, [t], 4)
    inherited = Dict(:x => 0.2, :school_1 => 0.5, :school_2 => 0.6, :school_3 => 0.7)
    @test encode(inherited) == encode(merge(inherited, Dict(:school_3 => 0.8)))
    @test encode(inherited) != encode(merge(inherited, Dict(:school_1 => 0.7)))
end

@testset "completed Bayesian resume exports the supplied checkpoint" begin
    mktempdir() do directory
        project, seed_path, _ = fixture_project(directory)
        observation_path = joinpath(directory, "observed.csv")
        write(observation_path, "day,value\n1,0.2\n2,0.3\n")
        profile_path = joinpath(directory, "fit.toml")
        profile = Dict(
            "launcher" => Dict("project_dir" => project, "base_config" => seed_path,
                               "output_dir" => joinpath(directory, "results")),
            "search" => Dict("optimizer" => "bayesian", "bayesian_batch_size" => 2,
                              "horizons" => [2], "random_starts" => 3, "survivors" => 1),
            "parameters" => [Dict("name" => "school", "path" => "transmission_probabilities.school",
                                  "lower" => 0.0, "upper" => 1.0)],
            "metrics" => [Dict("name" => "daily_detections", "file" => observation_path)])
        open(io -> TOML.print(io, profile), profile_path, "w")
        fit = load_fit_config(profile_path)
        @test fit.optimizer === :bayesian && fit.bayesian_batch_size == 2
        search_options = fit.options
        temporal_search((v, h, s) -> 0.2, fit.parameters; options=search_options,
                        optimizer=:bayesian, bayesian_batch_size=2)
        result_path = joinpath(search_options.checkpoint_dir, "stage_001_day_2.jls")
        resume_path = joinpath(directory, "saved.jls")
        cp(result_path, resume_path)
        temporal_search((v, h, s) -> 0.4, fit.parameters; options=search_options)
        @test load_checkpoint(result_path).optimizer === :heuristic

        fit_launcher(profile_path; resume_from=resume_path)
        report = JSON.parsefile(joinpath(fit.evaluator.config.output_dir, "fit_result.json"))
        @test report["optimizer"] == "bayesian" && report["bayesian_batch_size"] == 2
        @test report["data_score"] == 0.2
        @test report["best_config_seed"] == only(load_checkpoint(resume_path).replicate_seeds)
    end
end
