using DelimitedFiles
using MocosSimTemporalAdjustment
using Random
using Statistics

const DAYS = 180
const RMSE_LIMIT = 0.02
const PARAMETER_ERROR_LIMIT = 0.04

trajectory(values, days) = [
    values[:baseline] + values[:trend] * day / DAYS +
    values[:amplitude] * sinpi(day / 15) for day in days
]

rmse(predicted, observed) = sqrt(mean(abs2, predicted .- observed))

function main(output_root, seed)
    parameters = [
        Parameter(:baseline, 0.5, 1.5),
        Parameter(:trend, 0, 1),
        Parameter(:amplitude, 0, 0.5),
    ]
    rng = MersenneTwister(seed)
    truth = Dict(p.name => p.lower + rand(rng) * (p.upper - p.lower) for p in parameters)

    directory = mktempdir(mkpath(output_root); prefix="mocos-synthetic-", cleanup=false)
    target_path = joinpath(directory, "target.csv")
    open(target_path, "w") do io
        println(io, "day,value")
        for (day, value) in enumerate(trajectory(truth, 1:DAYS))
            println(io, day, ',', value)
        end
    end
    println("Saved target trajectory to ", target_path)

    observed = readdlm(target_path, ',', Float64; skipstart=1)[:, 2]
    evaluator = (values, horizon, _) ->
        rmse(trajectory(values, 1:horizon), view(observed, 1:horizon))
    options = SearchOptions(horizons=day_horizons(end_day=DAYS), survivors=16,
                            random_starts=256, trials_per_survivor=40,
                            initial_radius=0.15, radius_decay=0.8,
                            min_separation=0.03, seed=rand(rng, 1:typemax(Int)),
                            checkpoint_dir=joinpath(directory, "checkpoints"))
    finalists = temporal_search(evaluator, parameters; options)
    isempty(finalists) && error("The synthetic search returned no eligible finalists.")
    fit = first(finalists)
    errors = [abs(truth[p.name] - fit.values[p.name]) for p in parameters]

    for (p, error) in zip(parameters, errors)
        println(p.name, "  true=", truth[p.name], "  fitted=", fit.values[p.name],
                "  absolute error=", error)
    end
    println("Full-period RMSE  ", fit.score)
    fit.score <= RMSE_LIMIT ||
        error("Full-period RMSE exceeded $RMSE_LIMIT.")
    maximum(errors) <= PARAMETER_ERROR_LIMIT ||
        error("Absolute parameter error exceeded $PARAMETER_ERROR_LIMIT.")
end

length(ARGS) <= 2 || error("Usage: recover_synthetic.jl [output_root] [seed]")
output_root = isempty(ARGS) ? tempdir() : abspath(ARGS[1])
seed = length(ARGS) == 2 ? parse(UInt64, ARGS[2]) : UInt64(20260926)
main(output_root, seed)
