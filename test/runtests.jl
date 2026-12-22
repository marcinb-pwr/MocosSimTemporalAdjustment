using MocosSimTemporalAdjustment
using Test

@testset "progressive temporal search" begin
    directory = mktempdir()
    calls = Tuple{Int,Int}[]
    evaluator = function (values, horizon, seed)
        push!(calls, (horizon, seed))
        (values[:contact_rate] - 0.3)^2 + (values[:delay] - 4.0)^2 / horizon
    end
    parameters = [Parameter(:contact_rate, 0.05, 1.0; scale=:log),
                  Parameter(:delay, 1, 10)]
    options = SearchOptions(horizons=[7, 14], survivors=4, random_starts=30,
                            trials_per_survivor=5, repetitions=2, seed=42,
                            checkpoint_dir=directory)

    result = temporal_search(evaluator, parameters; options=options)

    @test length(result) == 4
    @test issorted(getfield.(result, :score))
    @test result[1].horizon == 14
    @test Set(first.(calls)) == Set([7, 14])
    @test length(result[1].replicate_scores) == 2
    checkpoint = load_checkpoint(joinpath(directory, "stage_002_day_14.jls"))
    @test checkpoint.horizon == 14
    @test getfield.(checkpoint.survivors, :score) == getfield.(result, :score)
end

include("launcher.jl")
include("execution.jl")
include("slurm_execution.jl")
include("temporal.jl")
include("temporal_controls.jl")
include("temporal_boundaries.jl")
include("validation.jl")
include("adaptive_checkpoints.jl")
include("optimizer_benchmark.jl")
include("bayesian_search.jl")
include("grid_warmup.jl")
include("starting_point.jl")
include("stage1_240.jl")

@testset "validation and failed simulations" begin
    @test_throws ArgumentError Parameter(:bad, 0, 1; scale=:log)
    options = SearchOptions(horizons=[2, 4], survivors=1, random_starts=2,
                            repetitions=1, checkpoint_dir=mktempdir())
    result = temporal_search((args...) -> NaN, [Parameter(:x, 0, 1)]; options=options)
    @test isempty(result)
    checkpoint = load_checkpoint(joinpath(options.checkpoint_dir, "stage_001_day_2.jls"))
    @test !checkpoint.accepted
    @test all(c -> c.replicate_scores == [Inf], only(checkpoint.round_evaluations))
    @test !isfile(joinpath(options.checkpoint_dir, "stage_002_day_4.jls"))
    @test_throws ArgumentError temporal_search((args...) -> 0,
        [Parameter(:x, 0, 1)]; options=options,
        initial=[Dict(:x => 2.0)])
end

@testset "replicate audit and resume policy" begin
    mktempdir() do directory
        parameters = [Parameter(:x, 0, 1)]
        options = SearchOptions(horizons=[2, 4], random_starts=1, survivors=2,
            repetitions=3, max_rounds_per_horizon=2, trials_per_survivor=0,
            checkpoint_dir=directory)
        initial = [Dict(:x => 0.0)]
        evaluator = (v, h, s) -> v[:x] == 0 ? NaN : (v[:x] + s % 3)
        full = temporal_search(evaluator, parameters; options, initial, min_successful_replicates=1)
        path = joinpath(directory, "stage_001_day_2.jls")
        checkpoint = load_checkpoint(path)
        @test checkpoint.min_successful_replicates == 1
        @test length(checkpoint.round_evaluations) == 2
        @test first(first(checkpoint.round_evaluations)).replicate_scores == fill(Inf, 3)
        @test all(c.replicate_scores == [evaluator(c.values, 2, seed) for seed in checkpoint.replicate_seeds]
                  for round in checkpoint.round_evaluations for c in round if isfinite(c.score))
        resumed = temporal_search(evaluator, parameters; options, resume_from=path)
        @test getfield.(resumed, :values) == getfield.(full, :values)
        @test getfield.(resumed, :replicate_scores) == getfield.(full, :replicate_scores)
        @test_throws ArgumentError temporal_search(evaluator, parameters;
            options, resume_from=path, min_successful_replicates=2)
    end
end
