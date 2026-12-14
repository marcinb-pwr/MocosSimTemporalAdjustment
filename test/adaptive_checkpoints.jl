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

struct AutonomousTestEvaluator{F,G}
    policy::MTA.AdaptiveCheckpoints
    score::F
    biased::G
    calls::Dict{Int,Vector{Tuple{Dict{Symbol,Float64},Int}}}
end

AutonomousTestEvaluator(policy, score, biased) = AutonomousTestEvaluator(policy, score, biased,
    Dict{Int,Vector{Tuple{Dict{Symbol,Float64},Int}}}())
MTA._checkpoint_policy(e::AutonomousTestEvaluator) = e.policy
function (e::AutonomousTestEvaluator)(values, day, seed)
    calls = get!(e.calls, day, Tuple{Dict{Symbol,Float64},Int}[])
    push!(calls, (copy(values), seed))
    e.score(values, day, length(calls))
end

function MTA._candidate_checkpoint(e::AutonomousTestEvaluator, candidate, seeds, nominal; allow_provisional)
    windows = MTA._checkpoint_windows(e.policy, candidate.horizon)
    observed = fill(100.0, candidate.horizon)
    sim = copy(observed)
    e.biased(candidate.values, candidate.horizon) && (sim[end-13:end] .+= 80)
    data = Dict("daily_detections" => MTA._window_counts(observed, sim, windows),
                "daily_deaths" => MTA._window_counts(observed, observed, windows))
    scores = filter(isfinite, candidate.replicate_scores)
    MTA._assess_checkpoint(e.policy, windows, fill(data, length(scores)), scores,
                          candidate.score, nominal; allow_provisional)
end

@testset "Autonomous thresholds and recovery through all Dec14 horizons" begin
    mktempdir() do directory
        profile = TOML.parsefile(joinpath(@__DIR__, "..", "experiments", "dec14.toml"))
        horizons = profile["search"]["horizons"]
        policy = adaptive_policy(profile["adaptive_checkpoints"]["anchors"]; mode="autonomous")
        stable = (; hard_breach=false, worsening=false)
        worsening = (; hard_breach=false, worsening=true)
        @test MTA._reference_threshold(policy, 0.25, [0.20, 0.25, 0.30], stable).threshold < 0.40
        @test MTA._reference_threshold(policy, 0.80, [0.70, 0.80, 0.90], stable).threshold > 0.80
        @test MTA._reference_threshold(policy, 0.80, [0.70, 0.80, 0.90], worsening).threshold ≈ 0.76

        score = (values, day, calls) -> day == 704 && calls <= 4 ? Inf : day < 300 ? 0.25 : 0.75
        biased = (values, day) -> day in (150, 730)
        evaluator = AutonomousTestEvaluator(policy, score, biased)
        options = SearchOptions(; horizons, random_starts=1, survivors=1, trials_per_survivor=0,
            repetitions=2, max_rounds_per_horizon=2, checkpoint_dir=directory)
        parameters = [Parameter(:school, 0.05, 0.40)]
        best = first(temporal_search(evaluator, parameters; options, initial=[Dict(:school => 0.20)]))
        @test best.horizon == 730 && best.score == 0.75
        @test sort!(collect(keys(evaluator.calls))) == horizons

        checkpoint(day) = joinpath(directory,
            "stage_$(lpad(findfirst(==(day), horizons), 3, '0'))_day_$(day).jls")
        early = load_checkpoint(checkpoint(60))
        @test early.accepted && early.adaptive_reference.threshold == 0.25
        @test early.adaptive_reference.source === :incoming && length(only(early.round_evaluations)) == 2
        deferred = load_checkpoint(checkpoint(150))
        @test deferred.needs_review && !deferred.accepted && deferred.rounds == 2
        final = load_checkpoint(checkpoint(730))
        @test final.needs_review && !final.accepted && final.review_horizons == [150, 730]
        @test final.adaptive_reference.threshold == 0.75 * 0.95
        @test length(load_checkpoint(checkpoint(704)).failed_batches) == 1
        @test evaluator.calls[704][1:4] == evaluator.calls[704][5:8]

        resumed = AutonomousTestEvaluator(policy, score, biased)
        @test first(temporal_search(resumed, parameters; options, resume_from=checkpoint(150))).horizon == 730
        @test minimum(keys(resumed.calls)) == 180
        @test load_checkpoint(checkpoint(730)).review_horizons == [150, 730]

        failed = AutonomousTestEvaluator(policy, (values, day, calls) -> Inf, biased)
        @test_throws ErrorException temporal_search(failed, parameters; options)
        stopped = load_checkpoint(checkpoint(60))
        @test stopped.status === :all_evaluations_failed && length(stopped.failed_batches) == 1
        @test collect(keys(failed.calls)) == [60]
    end
end

@testset "Autonomous repair can reopen a preceding interval" begin
    mktempdir() do directory
        policy = adaptive_policy([100]; mode="autonomous")
        t = TemporalParameter(:infection, "infection.params.interval_values", 0.05, 1.0,
                              [30, 60, 90], [0.5, 0.5, 0.5, 0.5])
        biased = (values, day) -> values[:infection_2] == 0.5
        evaluator = AutonomousTestEvaluator(policy, (v, d, n) -> biased(v,d) ? 0.75 : 0.30, biased)
        options = SearchOptions(horizons=[100], random_starts=1, survivors=1, repetitions=1,
            max_rounds_per_horizon=2, trials_per_survivor=0, checkpoint_dir=directory)
        best = first(temporal_search(evaluator, MTA._temporal_parameters([t]); options, temporal=[t],
                                     refit_previous_intervals=1, initial=[MTA._temporal_defaults([t])]))
        saved = load_checkpoint(joinpath(directory, "stage_001_day_100.jls"))
        @test best.values[:infection_2] != 0.5 && saved.rounds == 2 && saved.accepted
        @test saved.adaptive_reference.reference_score == 0.75
        @test all(c -> c.values[:infection_2] == 0.5, saved.round_evaluations[1])
    end
end

@testset "Day-730 local launcher fixture and fresh-seed validation" begin
    mktempdir() do directory
        project, seed_path, _ = fixture_project(directory)
        observations = joinpath(directory, "observed.csv")
        write(observations, "day,value\n" * join(("$day,0.80\n" for day in 1:730)))
        path = joinpath(directory, "fit.toml")
        profile = Dict{String,Any}(
            "launcher" => Dict("project_dir" => project, "base_config" => seed_path),
            "execution" => Dict("progress" => false, "max_workers" => 2),
            "search" => Dict("horizons" => [730],
                             "include_base_candidate" => true, "random_starts" => 1, "survivors" => 1),
            "scoring" => Dict("smoothing_days" => 1),
            "adaptive_checkpoints" => Dict("mode" => "autonomous", "anchors" => [730], "window_days" => 14,
                "limits" => Dict("daily_detections" => Dict("relative" => 0.2, "floor" => 100))),
            "parameters" => [Dict("path" => "transmission_probabilities.school", "lower" => 0.05, "upper" => 0.15)],
            "metrics" => [Dict("name" => "daily_detections", "file" => observations)])
        open(io -> TOML.print(io, profile), path, "w")
        fit = load_fit_config(path)
        result = first(fit_launcher(path))
        @test 0.4 < result.score <= 0.70000001 && result.horizon == 730
        checkpoint = joinpath(fit.options.checkpoint_dir, "stage_001_day_730.jls")
        saved = load_checkpoint(checkpoint)
        @test saved.accepted && saved.adaptive_assessment.replicate_seeds == saved.replicate_seeds
        validation = validate_launcher(path, checkpoint; repetitions=1)
        @test validation.passed && validation.score_tolerance ≈ 0.70
        report = JSON.parsefile(joinpath(validation.directory, "validation_result.json"))
        @test report["candidates"][1]["adaptive_assessment"]["decision"] == "confirmed"
    end
end
