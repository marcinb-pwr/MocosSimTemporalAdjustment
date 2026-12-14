function adaptive_policy(anchors; mode="enforce", window_days=14)
    limits = Dict("daily_detections" => MTA.CountLimit(relative=0.10, floor=10),
                  "daily_deaths" => MTA.CountLimit(relative=0.15, floor=5))
    MTA.AdaptiveCheckpoints(; mode, anchors, limits, window_days, max_provisional_days=14)
end

@testset "Adaptive checkpoint count and uncertainty rules" begin
    found = fill(100.0, 84)
    deaths = fill(10.0, 84)
    policy = adaptive_policy([28, 56, 84])
    windows = MTA._checkpoint_windows(policy, 56)
    function assess(simulated; score=0.39, allow_provisional=true, review=policy,
                    blocks=windows, scores=[0.40, 0.44, 0.46])
        evidence = [Dict("daily_detections" => MTA._window_counts(found, trajectory, blocks),
                         "daily_deaths" => MTA._window_counts(deaths, deaths, blocks))
                    for trajectory in simulated]
        MTA._assess_checkpoint(review, blocks, evidence, scores, score, 0.40; allow_provisional)
    end

    flat = copy(found)
    flat[1:14] .+= 4
    benign = assess(fill(flat, 3))
    @test benign.decision === :confirmed
    @test benign.metrics["daily_detections"].windows[end].median_error == 0
    @test assess(fill(flat, 3); score=0.44).decision === :provisional
    @test assess(fill(flat, 3); score=0.44, allow_provisional=false).decision === :refit
    @test assess(fill(flat, 3); score=0.49, scores=[0.1, 0.5, 0.9]).provisional_limit ≈ 0.48

    cancellation = copy(found)
    cancellation[29:42] .-= 50
    cancellation[43:56] .+= 50
    severe = assess(fill(cancellation, 3))
    @test severe.metrics["daily_detections"].windows[2].median_error == 0
    @test severe.hard_breach && severe.decision === :refit

    growing = copy(found)
    growing[29:42] .+= 4
    growing[43:56] .+= 12
    alert = assess(fill(growing, 3))
    @test alert.worsening && !alert.hard_breach && alert.cumulative_ok
    @test alert.decision === :refit

    receding = copy(found)
    receding[29:42] .+= 14
    receding[43:56] .+= 11
    later_anchor = adaptive_policy([56, 84])
    result = assess(fill(receding, 3); score=0.44, review=later_anchor,
                    blocks=MTA._checkpoint_windows(later_anchor, 56))
    @test result.recent_recovering && !result.recent_ok && result.decision === :provisional

    older = copy(found)
    older[1:28] .+= 40
    older[29:56] .-= 40
    rolled_back = assess(fill(older, 3); blocks=MTA._checkpoint_windows(policy, 84))
    @test rolled_back.recent_ok && rolled_back.hard_breach && rolled_back.decision === :refit

    discordant_seeds = assess([cancellation, 2 .* found .- cancellation, found];
                              scores=[0.2, 0.22, 0.24])
    @test discordant_seeds.metrics["daily_detections"].windows[end].median_error == 0
    @test discordant_seeds.hard_breach
    @test_throws ArgumentError MTA._check_adaptive_observations(policy, [56],
        [MetricTarget("daily_deaths", vcat(deaths[1:42], fill(missing, 14)))])
end

struct AdaptiveTestEvaluator
    policy::MTA.AdaptiveCheckpoints
    losses::Dict{Int,Float64}
    biased::Bool
end

(e::AdaptiveTestEvaluator)(values, day, seed) = e.losses[day]
MTA._checkpoint_policy(e::AdaptiveTestEvaluator) = e.policy
function MTA._candidate_checkpoint(e::AdaptiveTestEvaluator, candidate, seeds, nominal; allow_provisional)
    windows = MTA._checkpoint_windows(e.policy, candidate.horizon)
    observed = fill(100.0, candidate.horizon)
    sim = copy(observed)
    e.biased && (sim[end-13:end] .+= 80)
    data = Dict("daily_detections" => MTA._window_counts(observed, sim, windows),
                "daily_deaths" => MTA._window_counts(observed, observed, windows))
    MTA._assess_checkpoint(e.policy, windows, fill(data, length(seeds)), candidate.replicate_scores,
                          candidate.score, nominal; allow_provisional)
end

@testset "Provisional stages persist through resume and cannot finish a fit" begin
    mktempdir() do directory
        policy = adaptive_policy([690, 730])
        options = SearchOptions(horizons=[690,704,716,730], random_starts=1, survivors=1,
            trials_per_survivor=0, repetitions=2, score_tolerance=0.40, checkpoint_dir=directory)
        parameter = [Parameter(:school, 0.05, 0.4)]
        losses = Dict(690=>0.39,704=>0.42,716=>0.42,730=>0.42)
        evaluator = AdaptiveTestEvaluator(policy, losses, false)
        @test_throws ErrorException temporal_search(evaluator, parameter; options)
        checkpoint = joinpath(directory, "stage_002_day_704.jls")
        provisional = load_checkpoint(checkpoint)
        @test provisional.provisional && !provisional.accepted
        @test provisional.last_confirmed == "stage_001_day_690.jls"
        rejected = load_checkpoint(joinpath(directory, "stage_003_day_716.jls"))
        @test rejected.previous_provisional && rejected.status === :refit
        @test_throws ErrorException temporal_search(evaluator, parameter; options, resume_from=checkpoint)

        losses[716] = 0.39
        @test_throws ErrorException temporal_search(evaluator, parameter; options, resume_from=checkpoint)
        @test load_checkpoint(joinpath(directory, "stage_004_day_730.jls")).status === :refit
        losses[730] = 0.39
        @test first(temporal_search(evaluator, parameter; options, resume_from=checkpoint)).horizon == 730
        final = JSON.parsefile(joinpath(directory, "stage_004_day_730.json"))
        @test final["status"] == "confirmed" && final["selected"]["cumulative_ok"]

        biased = AdaptiveTestEvaluator(adaptive_policy([730]), Dict(730=>.20), true)
        bayesian = SearchOptions(horizons=[730], random_starts=5, survivors=1, repetitions=1,
            score_tolerance=0.4, checkpoint_dir=joinpath(directory,"bayes"))
        @test_throws ErrorException temporal_search(biased, parameter; options=bayesian,
            optimizer=:bayesian, bayesian_batch_size=1)
        saved = load_checkpoint(joinpath(bayesian.checkpoint_dir,"stage_001_day_730.jls"))
        @test saved.tolerance_met && !saved.accepted && length(only(saved.round_evaluations)) == 5
        shadow = AdaptiveTestEvaluator(adaptive_policy([730]; mode="shadow"), biased.losses, true)
        @test first(temporal_search(shadow, parameter; options=bayesian)).horizon == 730
        @test load_checkpoint(joinpath(bayesian.checkpoint_dir,"stage_001_day_730.jls")).adaptive_assessment.decision === :refit
    end
end

@testset "Day-730 local launcher fixture and fresh-seed validation" begin
    mktempdir() do directory
        project, seed_path, _ = fixture_project(directory)
        observations = joinpath(directory, "observed.csv")
        write(observations, "day,value\n" * join(("$day,0.10\n" for day in 1:730)))
        path = joinpath(directory, "fit.toml")
        profile = Dict{String,Any}(
            "launcher" => Dict("project_dir" => project, "base_config" => seed_path),
            "execution" => Dict("progress" => false, "max_workers" => 2),
            "search" => Dict("horizons" => [730], "score_tolerance" => 0.20,
                             "include_base_candidate" => true, "random_starts" => 1, "survivors" => 1),
            "scoring" => Dict("smoothing_days" => 1),
            "adaptive_checkpoints" => Dict("mode" => "enforce", "anchors" => [730], "window_days" => 14,
                "limits" => Dict("daily_detections" => Dict("relative" => 0.2, "floor" => 0.5))),
            "parameters" => [Dict("path" => "transmission_probabilities.school", "lower" => 0.0, "upper" => 1.0)],
            "metrics" => [Dict("name" => "daily_detections", "file" => observations)])
        open(io -> TOML.print(io, profile), path, "w")
        fit = load_fit_config(path)
        result = first(fit_launcher(path))
        @test result.score ≈ 0.0 && result.horizon == 730
        checkpoint = joinpath(fit.options.checkpoint_dir, "stage_001_day_730.jls")
        saved = load_checkpoint(checkpoint)
        @test saved.accepted && saved.adaptive_assessment.replicate_seeds == saved.replicate_seeds
        validation = validate_launcher(path, checkpoint; repetitions=1)
        @test validation.passed && validation.score_tolerance == 0.20
        report = JSON.parsefile(joinpath(validation.directory, "validation_result.json"))
        @test report["candidates"][1]["adaptive_assessment"]["decision"] == "confirmed"
    end
end
